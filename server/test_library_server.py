import base64
import io
import json
import os
import sys
import tarfile
import tempfile
import threading
import unittest
from pathlib import Path
from urllib.error import HTTPError
from urllib.request import Request, urlopen

sys.path.insert(0, str(Path(__file__).resolve().parent))
os.environ["LIBRARY_SYNC_QUIET"] = "1"
from library_server import FastHTTPServer, Library, atomic_json, build_pairing_code, handler, prepare_quick_start, select_entries


class LibraryServerTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.books = self.root / "Library"
        self.selection = self.root / "Selected"
        self.books.mkdir()
        (self.books / "Comics").mkdir()
        self.book = self.books / "Comics/Issue 01.pdf"
        self.book.write_bytes(b"%PDF-1.4\nhello library sync\n")
        self.config_path = self.root / "config/server.json"
        self.config = {
            "version": 1,
            "library_id": "test-library-id",
            "token": "test-only-token-0123456789abcdef0123456789",
            "selection_dir": str(self.selection),
            "library_dir": str(self.books),
            "sidecar_backup_dir": str(self.root / "backups"),
            "bind": ["127.0.0.1"],
            "port": 0,
            "max_bytes": 1024 * 1024,
            "reserve_bytes": 1024,
        }
        atomic_json(self.config_path, self.config)
        select_entries(self.config, ["Comics"])
        self.lib = Library(self.config, self.config_path)

    def tearDown(self):
        self.temp.cleanup()

    def test_selection_references_files_without_copying_and_updates_hash(self):
        self.assertTrue((self.selection / "Comics").is_symlink())
        old = self.lib.manifest(force=True)
        self.assertEqual(old["files"][0]["path"], "Comics/Issue 01.pdf")
        self.book.write_bytes(b"updated payload")
        new = self.lib.manifest(force=True)
        self.assertNotEqual(old["files"][0]["sha256"], new["files"][0]["sha256"])
        self.assertNotEqual(old["snapshot_id"], new["snapshot_id"])

    def test_same_size_edit_with_restored_mtime_invalidates_cache(self):
        first = self.lib.manifest(force=True)
        stamp = self.book.stat()
        original = self.book.read_bytes()
        self.book.write_bytes(b"X" * len(original))
        os.utime(self.book, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
        second = self.lib.manifest(force=True)
        self.assertNotEqual(first["files"][0]["sha256"], second["files"][0]["sha256"])

    def test_rejects_external_symlink_and_oversize(self):
        outside = self.root / "private.pdf"
        outside.write_text("private")
        (self.selection / "private.pdf").symlink_to(outside)
        with self.assertRaises(ValueError):
            self.lib.manifest(force=True)
        (self.selection / "private.pdf").unlink()
        self.lib.config["max_bytes"] = 1
        with self.assertRaises(ValueError):
            self.lib.manifest(force=True)

    def test_case_collision_and_real_selection_file_are_safe(self):
        (self.books / "Comics/issue 01.pdf").write_bytes(b"different")
        with self.assertRaises(ValueError):
            self.lib.manifest(force=True)
        (self.selection / "keep.epub").write_bytes(b"user-owned")
        select_entries(self.config, ["Comics"])
        self.assertEqual((self.selection / "keep.epub").read_bytes(), b"user-owned")

    def test_selection_marker_cannot_remove_an_outside_link(self):
        outside = self.root / "other-link"
        outside.symlink_to(self.book)
        atomic_json(self.selection / ".selection.json", {"../other-link": str(self.book)})
        with self.assertRaises(ValueError):
            select_entries(self.config, ["Comics"])
        self.assertTrue(outside.is_symlink())
        self.assertTrue((self.selection / "Comics").is_symlink())

    def test_sidecar_backup_rejects_book_files_and_path_escape(self):
        def make_tar(name, value=b"note"):
            data = io.BytesIO()
            with tarfile.open(fileobj=data, mode="w") as archive:
                info = tarfile.TarInfo(name)
                info.size = len(value)
                archive.addfile(info, io.BytesIO(value))
            return data.getvalue()

        valid = make_tar("Comics/Issue 01.sdr/metadata.pdf.lua")
        self.assertTrue(self.lib.backup_sidecars(io.BytesIO(valid), len(valid))["stored"])
        for name in ["outside.pdf", "../../escape.sdr/file", "/absolute.sdr/file"]:
            data = make_tar(name)
            with self.assertRaises(ValueError):
                self.lib.backup_sidecars(io.BytesIO(data), len(data))
        self.assertEqual(len(list((self.root / "backups").glob("sidecars-*.tar"))), 1)

    def test_authenticated_manifest_and_resumable_download(self):
        server = FastHTTPServer(("127.0.0.1", 0), handler(self.lib))
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        url = f"http://127.0.0.1:{server.server_port}"
        headers = {"Authorization": "Bearer " + self.config["token"]}
        try:
            with self.assertRaises(HTTPError) as error:
                urlopen(url + "/v1/manifest")
            self.assertEqual(error.exception.code, 401)
            error.exception.close()
            with urlopen(Request(url + "/v1/manifest", headers=headers)) as response:
                manifest = json.load(response)
            digest = manifest["files"][0]["sha256"]
            with urlopen(Request(url + "/v1/files/" + digest, headers={**headers, "Range": "bytes=6-"})) as response:
                self.assertEqual(response.status, 206)
                self.assertEqual(response.headers.get("Accept-Ranges"), "bytes")
                self.assertEqual(int(response.headers.get("Content-Length", "-1")), len(self.book.read_bytes()) - 6)
                self.assertEqual(response.read(), self.book.read_bytes()[6:])
            with self.assertRaises(HTTPError) as error:
                urlopen(Request(url + "/v1/files/" + digest, headers={**headers, "Range": "bytes=9999-"}))
            self.assertEqual(error.exception.code, 416)
            error.exception.close()
        finally:
            server.shutdown()
            server.server_close()
            thread.join()

    def test_quick_start_config_and_pairing_code(self):
        cfg_path = self.root / "quick/server.json"
        cfg, urls, pairing = prepare_quick_start(cfg_path, self.books, ["0.0.0.0"], 8199, 25, 2)
        self.assertEqual(cfg["library_dir"], str(self.books.resolve()))
        self.assertEqual(cfg["selection_dir"], str(self.books.resolve()))
        self.assertEqual(cfg["max_bytes"], 25 * 1024 ** 3)
        self.assertEqual(cfg["reserve_bytes"], 2 * 1024 ** 3)
        self.assertTrue(len(cfg["token"]) >= 32)
        self.assertTrue(urls)
        self.assertTrue(pairing.startswith("lsync://"))
        b64 = pairing[len("lsync://"):]
        b64 += "=" * (-len(b64) % 4)
        decoded = json.loads(base64.urlsafe_b64decode(b64).decode("utf-8"))
        self.assertEqual(decoded["t"], cfg["token"])
        self.assertEqual(decoded["u"], urls)
        self.assertEqual(build_pairing_code(urls, cfg["token"]), pairing)


if __name__ == "__main__":
    unittest.main()
