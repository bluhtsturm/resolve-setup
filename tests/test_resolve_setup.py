#!/usr/bin/env python3
"""Regression tests for resolve-setup.sh and resolve-setup.de.sh.

    python3 tests/test_resolve_setup.py

Run as a normal user, the scripts refuse to run as root. Nothing outside a
temporary directory is touched: every test works on a copy of the script
whose system paths point into that directory, and sudo, apt, ldd, clinfo and
pgrep are replaced by small stand-ins. Needs bash, GNU tools, procps and unzip.

R01 to R16 refer to the findings these tests were written for.
"""

import os
import re
import shlex
import subprocess
import tempfile
import unittest
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

# Shortened, but otherwise real clinfo output: platforms are listed twice and
# the last part repeats device names without their properties.
CLINFO = """\
Number of platforms                               2
  Platform Name                                   Portable Computing Language
  Platform Vendor                                 The pocl project
  Platform Name                                   rusticl
  Platform Vendor                                 Mesa/X.org

  Platform Name                                   Portable Computing Language
Number of devices                                 1
  Device Name                                     cpu-skylake
  Image support                                   Yes

  Platform Name                                   rusticl
{rusticl}
NULL platform behavior
  clCreateContextFromType(NULL, CL_DEVICE_TYPE_ALL)  Success (1)
    Platform Name                                 rusticl
    Device Name                                   AMD Radeon 680M (radeonsi)
"""


def clinfo(*devices):
    lines = [f"Number of devices                                 {len(devices)}"]
    for name, image in devices:
        lines += [
            f"  Device Name                                     {name}",
            "    Max number of images                          128",
            f"  Image support                                   {image}",
        ]
    return CLINFO.format(rusticl="\n".join(lines))


def desktop(exec_line, extra=""):
    return f"[Desktop Entry]\nType=Application\nName=Demo\nExec={exec_line}\nDBusActivatable=true\n{extra}"


class Base:
    script = ""
    msg = {}

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.box = Path(tmp.name)
        b = self.box
        self.binary = b / "opt/resolve/bin/resolve"
        self.libs = b / "opt/resolve/libs"
        self.disabled = self.libs / "disabled"
        self.wrapper = b / "local/bin/resolve"
        self.wrapper_backup = b / "local/bin/resolve.resolve-setup-backup"
        self.system = b / "share"
        self.apps = b / "data/applications"
        self.backups = b / "data/resolve-setup/backups"
        for d in ("temp", "home", "share", "local/share", "local/bin", "data/applications"):
            (b / d).mkdir(parents=True)
        self.libs.mkdir(parents=True)
        self.put(self.binary, "#!/bin/sh\n", 0o755)
        self.tool("sudo", '[[ $1 == -v ]] && exit 0; echo "$*" >> "$BOX/sudo.log"; exec "$@"')
        self.tool("apt-get", '[[ $1 == update ]] && touch "$BOX/refreshed"; exit 0')
        self.tool("apt-cache", 'echo "  Candidate: 1"')
        self.tool("date", "echo 20000101010101")
        self.tool("pgrep", "exit 1")
        self.tool("update-desktop-database", "exit 0")
        self.ldd("")
        self.clinfo(clinfo(("AMD Radeon 680M (radeonsi)", "Yes")))
        self.copy = self.install_script((ROOT / self.script).read_text())

    def install_script(self, text, name="setup.sh"):
        for old, new in {
            "RESOLVE_ROOT=/opt/resolve\n": 'RESOLVE_ROOT="$BOX/opt/resolve"\n',
            "WRAPPER=/usr/local/bin/resolve\n": 'WRAPPER="$BOX/local/bin/resolve"\n',
            "SYSDIRS=(/usr/share/applications /usr/local/share/applications)":
                'SYSDIRS=("$BOX/share" "$BOX/local/share")',
            "/proc/$pid/environ": "$BOX/proc/$pid/environ",
        }.items():
            self.assertIn(old, text, "system path not found, adapt the test setup")
            text = text.replace(old, new)
        return self.put(self.box / "script" / name, text)

    # --- helpers

    def put(self, path, text="", mode=0o644):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.unlink(missing_ok=True)
        path.write_text(text)
        path.chmod(mode)
        return path

    def tool(self, name, body):
        self.put(self.box / "tools" / name, f"#!/bin/bash\n{body}\n", 0o755)

    def ldd(self, output, rc=0):
        self.put(self.box / "ldd.txt", output)
        self.tool("ldd", f'cat "$BOX/ldd.txt"; exit {rc}')

    def clinfo(self, output):
        self.put(self.box / "clinfo.txt", output)
        self.tool("clinfo", 'cat "$BOX/clinfo.txt"')

    def process(self, environ, mode=0o400):
        self.tool("pgrep", "echo 123")
        self.put(self.box / "proc/123/environ", environ, mode)

    def run_script(self, *args, rc=0, cwd=None, script=None):
        p = subprocess.run(
            ["bash", str(script or self.copy), *map(str, args)],
            cwd=cwd or self.box, input="", capture_output=True, text=True, timeout=30,
            env={
                "PATH": f"{self.box}/tools:/usr/bin:/bin", "USER": "test", "LC_ALL": "C.UTF-8",
                "HOME": str(self.box / "home"), "XDG_DATA_HOME": str(self.box / "data"),
                "TMPDIR": str(self.box / "temp"), "BOX": str(self.box),
            },
        )
        out = p.stdout + p.stderr
        self.assertEqual(p.returncode, rc, out)
        self.assertEqual(list((self.box / "temp").iterdir()), [], "temporary files left behind")
        self.assertEqual(list(self.apps.glob(".resolve-setup*")), [], "temporary files left behind")
        return out

    def configure(self, *args, **kw):
        return self.run_script("--skip-install", "--skip-deps", "-y", *args, **kw)

    def exec_of(self, path):
        lines = [x[5:] for x in path.read_text().splitlines() if x.startswith("Exec=")]
        return [shlex.split(x) for x in lines]

    def snapshot(self, *dirs):
        return {
            str(p): os.readlink(p) if p.is_symlink() else (p.read_bytes(), p.stat().st_mode)
            for d in dirs for p in Path(d).rglob("*") if p.is_symlink() or p.is_file()
        }

    def backup_texts(self):
        return [p.read_text() for p in self.backups.glob("*")] if self.backups.exists() else []

    # --- setup and teardown

    def test_setup_then_undo_leaves_nothing_behind(self):
        self.put(self.system / "resolve.desktop", desktop(f"{self.binary} %u"))
        self.configure()
        entry = self.apps / "resolve.desktop"
        self.assertEqual(self.exec_of(entry), [[str(self.wrapper), "%u"]])
        self.assertIn("DBusActivatable=false", entry.read_text())
        self.assertIn("export RUSTICL_ENABLE=radeonsi\n", self.wrapper.read_text())
        self.assertTrue(os.access(self.wrapper, os.X_OK))
        self.run_script("--undo")
        self.assertEqual(list(self.apps.iterdir()), [])
        self.assertEqual(list(self.wrapper.parent.iterdir()), [])

    def test_dry_run_changes_nothing(self):
        self.put(self.system / "resolve.desktop", desktop(f"{self.binary} %u"))
        self.put(self.apps / "resolve.desktop", "mine")
        self.put(self.wrapper, "mine", 0o755)
        self.put(self.libs / "libglib-2.0.so.0", "x")
        before = self.snapshot(self.box / "opt", self.box / "local", self.box / "data")
        self.run_script("--dry-run", "--skip-install")
        self.configure()
        changed = self.snapshot(self.box / "opt", self.box / "local", self.box / "data")
        self.assertNotEqual(before, changed)
        self.run_script("--dry-run", "--undo")
        self.run_script("--dry-run", "--restore-libs")
        self.assertEqual(changed, self.snapshot(self.box / "opt", self.box / "local", self.box / "data"))

    def test_r01_undo_keeps_foreign_entries(self):
        self.configure()
        kept = [
            self.put(self.apps / "comment.desktop", desktop("/bin/true", f"Comment={self.wrapper}\n")),
            self.put(self.apps / "argument.desktop", desktop(f"xdg-open {self.wrapper}")),
            self.put(self.apps / "longer.desktop", desktop(f"{self.wrapper}-helper")),
        ]
        before = [p.read_bytes() for p in kept]
        self.run_script("--undo")
        self.assertEqual(before, [p.read_bytes() for p in kept])

    def test_r01_undo_backs_up_an_edited_entry(self):
        self.configure()
        entry = self.apps / "davinci-resolve.desktop"
        edited = entry.read_text().replace("Name=", "Name=My ")
        entry.write_text(edited)
        self.run_script("--undo")
        self.assertFalse(entry.exists())
        self.assertIn(edited, self.backup_texts())

    def test_r02_foreign_wrapper_survives_setup_and_undo(self):
        self.put(self.wrapper, "#!/bin/sh\necho mine\n", 0o750)
        before = self.snapshot(self.wrapper.parent)
        self.configure()
        self.configure("--gpu-driver", "iris")
        self.assertIn("RUSTICL_ENABLE=iris", self.wrapper.read_text())
        self.assertEqual(self.wrapper_backup.read_text(), "#!/bin/sh\necho mine\n")
        self.run_script("--undo")
        self.assertEqual(before, self.snapshot(self.wrapper.parent))

    def test_r02_symlink_wrapper_survives_setup_and_undo(self):
        self.wrapper.symlink_to(self.binary)
        self.configure()
        self.assertFalse(self.wrapper.is_symlink())
        self.assertEqual(self.binary.read_text(), "#!/bin/sh\n")
        self.run_script("--undo")
        self.assertEqual(os.readlink(self.wrapper), str(self.binary))

    def test_r02_undo_without_setup_keeps_foreign_wrapper_and_its_entries(self):
        self.put(self.wrapper, "#!/bin/sh\necho mine\n", 0o755)
        self.put(self.apps / "mine.desktop", desktop(f"{self.wrapper} %u"))
        before = self.snapshot(self.box / "local", self.box / "data")
        self.run_script("--undo")
        self.assertEqual(before, self.snapshot(self.box / "local", self.box / "data"))

    def test_r02_edited_wrapper_is_backed_up_but_not_restored(self):
        self.configure()
        edited = self.wrapper.read_text().replace("exec ", "export MY=1\nexec ")
        self.wrapper.write_text(edited)
        self.configure()
        self.assertEqual(self.wrapper_backup.read_text(), edited)
        self.run_script("--undo")
        self.assertFalse(self.wrapper.exists())
        self.assertEqual(self.wrapper_backup.read_text(), edited)

    def test_r02_failed_write_puts_the_old_wrapper_back(self):
        self.put(self.wrapper, "mine", 0o755)
        self.tool("sudo", '[[ $1 == -v ]] && exit 0; [[ $1 == install ]] && exit 1; exec "$@"')
        self.configure(rc=1)
        self.assertEqual(self.wrapper.read_text(), "mine")

    def test_r02_wrapper_of_the_other_language_is_recognised(self):
        other = {"resolve-setup.sh": "resolve-setup.de.sh"}.get(self.script, "resolve-setup.sh")
        self.configure(script=self.install_script((ROOT / other).read_text(), "other.sh"))
        self.configure()
        self.assertFalse(self.wrapper_backup.exists())
        self.run_script("--undo")
        self.assertEqual(list(self.wrapper.parent.iterdir()), [])

    def test_r03_personal_entry_without_system_file_comes_back(self):
        entry = self.put(self.apps / "davinci-resolve.desktop", desktop("/bin/true"))
        before = self.snapshot(self.apps)
        self.configure()
        self.assertEqual(self.exec_of(entry), [[str(self.wrapper), "%u"]])
        self.run_script("--undo")
        self.assertEqual(before, self.snapshot(self.apps))

    def test_r03_no_replacement_without_backup(self):
        entry = self.put(self.apps / "davinci-resolve.desktop", desktop("/bin/true"))
        self.put(self.box / "data/resolve-setup", "a file where the directory should be")
        self.configure(rc=1)
        self.assertEqual(entry.read_text(), desktop("/bin/true"))

    def test_r03_symlinked_entry_does_not_write_through_the_link(self):
        real = self.put(self.box / "dotfiles/my.desktop", desktop("/bin/true"))
        entry = self.apps / "davinci-resolve.desktop"
        entry.symlink_to(real)
        self.configure()
        self.assertEqual(real.read_text(), desktop("/bin/true"))
        self.run_script("--undo")
        self.assertEqual(os.readlink(entry), str(real))

    def test_r14_repeated_runs_keep_the_personal_entry(self):
        self.put(self.system / "resolve.desktop", desktop(f"{self.binary} %u"))
        self.put(self.apps / "resolve.desktop", "mine 1")
        self.configure()
        self.configure()
        self.assertEqual(self.backup_texts(), ["mine 1"])
        self.put(self.apps / "resolve.desktop", "mine 2")
        self.configure()
        self.assertEqual(sorted(self.backup_texts()), ["mine 1", "mine 2"])
        self.run_script("--undo")
        self.assertEqual((self.apps / "resolve.desktop").read_text(), "mine 2")

    def test_r14_same_file_name_in_both_system_directories(self):
        self.put(self.system / "resolve.desktop", desktop(f"{self.binary} %u"))
        self.put(self.box / "local/share/resolve.desktop", desktop(f"{self.binary} %F"))
        self.put(self.apps / "resolve.desktop", "mine")
        self.configure()
        self.configure()
        self.assertEqual(self.backup_texts(), ["mine"])
        self.assertEqual(self.exec_of(self.apps / "resolve.desktop"), [[str(self.wrapper), "%F"]])

    # --- menu entry

    def test_r06_quotes_env_prefix_and_actions(self):
        exe = self.binary
        self.put(self.system / "a.desktop", desktop(f'"{exe}" %U'))
        self.put(self.system / "b.desktop", desktop(f'env A=1 "B=x y" {exe} "two words" %u'))
        self.put(self.system / "c.desktop", desktop(
            f"{exe}", f"\n[Desktop Action x]\nExec={exe} -x\n\n[Desktop Action y]\nExec=/bin/y %u\n"))
        self.configure()
        w = str(self.wrapper)
        self.assertEqual(self.exec_of(self.apps / "a.desktop"), [[w, "%U"]])
        self.assertEqual(self.exec_of(self.apps / "b.desktop"), [[w, "two words", "%u"]])
        self.assertEqual(self.exec_of(self.apps / "c.desktop"), [[w], [w, "-x"], ["/bin/y", "%u"]])

    def test_r07_only_entries_that_start_resolve(self):
        exe = self.binary
        self.put(self.system / "helper.desktop", desktop(f"{exe}-helper"))
        self.put(self.system / "argument.desktop", desktop(f"xdg-open {exe}"))
        self.put(self.system / "comment.desktop", desktop("/bin/true", f"Comment={exe}\nTryExec={exe}\n"))
        self.configure()
        self.assertEqual([p.name for p in self.apps.iterdir()], ["davinci-resolve.desktop"])

    # --- libraries

    def test_r04_restore_without_conflict(self):
        self.put(self.libs / "libglib-2.0.so.0.1", "x")
        (self.libs / "libglib-2.0.so.0").symlink_to("libglib-2.0.so.0.1")
        before = self.snapshot(self.libs)
        self.configure()
        self.assertEqual(len(list(self.disabled.iterdir())), 2)
        self.run_script("--restore-libs")
        self.assertEqual(before, self.snapshot(self.libs))

    def test_r04_restore_keeps_newer_files_and_links(self):
        self.put(self.disabled / "libglib-2.0.so.0", "old")
        self.put(self.disabled / "libgio-2.0.so.0", "old")
        self.put(self.disabled / "libgmodule-2.0.so.0", "old")
        self.put(self.libs / "libglib-2.0.so.0", "new")
        (self.libs / "libgio-2.0.so.0").symlink_to("dangling")
        out = self.run_script("--restore-libs")
        self.assertEqual((self.libs / "libglib-2.0.so.0").read_text(), "new")
        self.assertEqual((self.disabled / "libglib-2.0.so.0").read_text(), "old")
        self.assertEqual(os.readlink(self.libs / "libgio-2.0.so.0"), "dangling")
        self.assertEqual((self.disabled / "libgio-2.0.so.0").read_text(), "old")
        self.assertEqual((self.libs / "libgmodule-2.0.so.0").read_text(), "old")
        self.assertIn("libglib-2.0.so.0", out)

    def test_r05_failed_move_is_an_error(self):
        lib = self.put(self.libs / "libgio-2.0.so.0", "x")
        for failing in ("mv", "mkdir"):
            self.tool("sudo", f'[[ $1 == -v ]] && exit 0; [[ $1 == {failing} ]] && exit 1; exec "$@"')
            out = self.configure(rc=1)
            self.assertTrue(lib.exists())
            self.assertNotIn(self.msg["moved"], out)
            self.assertFalse(self.wrapper.exists())

    def test_r09_missing_library_despite_exit_code_0(self):
        self.ldd("\tlibDemo.so => not found\nundefined symbol: _ZNSt3foo\t(./resolve)\n")
        cxx = self.put(self.libs / "libc++.so.1", "x")
        for out in (self.run_script("--check"), self.configure()):
            self.assertIn("libDemo.so => not found", out)
            self.assertNotIn(self.msg["linked"], out)
        self.assertTrue(cxx.exists(), "libc++ is not the cause and has to stay")

    def test_r09_failed_check_is_not_a_success(self):
        self.ldd("\tnot a dynamic executable\n", rc=1)
        out = self.run_script("--check")
        self.assertIn("not a dynamic executable", out)
        self.assertNotIn(self.msg["linked"], out)
        self.binary.unlink()
        self.assertNotIn(self.msg["linked"], self.run_script("--check"))

    def test_libcxx_fallback(self):
        self.put(self.libs / "libc++.so.1", "x")
        self.tool("ldd", '[[ -e $BOX/opt/resolve/libs/libc++.so.1 ]] && '
                         'echo "undefined symbol: _ZNSt3foo (./resolve)"; exit 0')
        self.assertIn(self.msg["linked"], self.configure())
        self.assertTrue((self.disabled / "libc++.so.1").exists())

    def test_r16_long_symbol_list(self):
        self.ldd("".join(f"undefined symbol: g_some_rather_long_name_{i}\n" for i in range(6000)))
        for out in (self.run_script("--check"), self.configure()):
            self.assertEqual(out.count("g_some_rather_long_name_"), 5)
            self.assertIn("5995", out)

    # --- check

    def check_process_says(self, environ, good):
        self.process(environ)
        out = self.run_script("--check")
        (self.assertIn if good else self.assertNotIn)(self.msg["environment"], out)
        return out

    def test_r08_process_environment(self):
        self.configure("--gpu-driver", "iris")
        self.check_process_says("RUSTICL_ENABLE=iris\0QT_QPA_PLATFORM=xcb\0", True)
        self.check_process_says("QT_QPA_PLATFORM=xcb\0", False)
        self.check_process_says("RUSTICL_ENABLE=iris\0", False)
        self.check_process_says("RUSTICL_ENABLE=radeonsi\0QT_QPA_PLATFORM=xcb\0", False)
        self.process("", mode=0o000)
        out = self.run_script("--check")
        self.assertIn("123", out)
        self.assertNotIn(self.msg["environment"], out)

    def test_other_process_with_the_path_as_argument_is_not_resolve(self):
        self.tool("pgrep", 'exec /usr/bin/pgrep "$@"')
        with subprocess.Popen(["bash", "-c", "read", str(self.binary)], stdin=subprocess.PIPE) as p:
            out = self.run_script("--check")
            p.stdin.close()
        self.assertIn(self.msg["not_running"], out)

    def test_r12_unusual_wrappers_do_not_stop_the_check(self):
        self.put(self.wrapper, "#!/bin/sh\n", 0o755)
        self.assertIn(self.msg["process"], self.run_script("--check"))
        self.wrapper.chmod(0o000)
        self.assertIn(self.msg["process"], self.run_script("--check"))
        self.wrapper.unlink()
        self.wrapper.symlink_to("/nowhere")
        self.assertIn(self.msg["process"], self.run_script("--check"))

    def test_r13_only_rusticl_devices_count(self):
        out = self.run_script("--check")
        self.assertEqual(out.count("Radeon"), 1)
        self.assertNotIn("skylake", out)
        self.assertNotIn(self.msg["no_image"], out)

        self.clinfo(clinfo(("Radeon A", "No"), ("Radeon B", "Yes")))
        out = self.run_script("--check")
        self.assertRegex(out, r"!.*Radeon A")
        self.assertRegex(out, r"OK.*Radeon B")
        self.assertNotIn(self.msg["no_image"], out)

        self.clinfo(clinfo(("Radeon A", "No")))
        self.assertIn(self.msg["no_image"], self.run_script("--check"))

    def test_r13_platform_without_devices(self):
        self.clinfo(clinfo())
        out = self.run_script("--check")
        self.assertNotIn("Radeon", out)
        self.assertNotIn(self.msg["platform"], out)

    # --- installer and packages

    def test_r10_packages_are_selected_after_the_update(self):
        self.tool("apt-cache", 'if [[ $2 == xwayland || ( $2 == clinfo && ! -e $BOX/refreshed ) ]]; '
                               'then echo "  Candidate: (none)"; else echo "  Candidate: 1"; fi')
        self.run_script("--skip-install", "-y")
        log = (self.box / "sudo.log").read_text()
        packages = re.search(r"^apt-get install -y (.*)$", log, re.M).group(1).split()
        self.assertIn("clinfo", packages)
        self.assertNotIn("xwayland", packages)

    def chosen(self, *files):
        for f in files:
            self.put(self.box / f, "", 0o755)
        out = self.run_script("--dry-run", "--skip-deps", cwd=self.box / "a")
        for f in files:
            (self.box / f).unlink()
        return re.search(r"SKIP_PACKAGE_CHECK=1 (\S+)", out).group(1).removeprefix(f"{self.box}/")

    def test_r11_highest_version_wins(self):
        name = "DaVinci_Resolve_{}_Linux.run".format
        for low, high in (("19.0", "21.1"), ("20.0", "20.0.1"), ("20.0b2", "20.0"), ("9.3", "10.0"),
                          ("21.1", "Studio_21.1")):
            for a, b in ((low, high), (high, low)):
                files = f"a/{name(a)}", f"script/{name(b)}"
                self.assertIn(name(high), self.chosen(*files), files)

    def zip_installer(self, member="DaVinci_Resolve_21.1_Linux.run"):
        path = self.box / "DaVinci_Resolve_21.1_Linux.zip"
        with zipfile.ZipFile(path, "w") as z:
            z.writestr("Linux_Installation_Instructions.pdf", "x")
            z.writestr(member, '#!/bin/sh\necho "$SKIP_PACKAGE_CHECK $*" > "$BOX/installed"\n')
        return path

    def test_r15_dry_run_does_not_extract(self):
        self.tool("unzip", '[[ " $* " == *" -d "* ]] && touch "$BOX/extracted"; exec /usr/bin/unzip "$@"')
        archive = self.zip_installer()
        out = self.run_script("--dry-run", "--skip-deps", archive)
        self.assertIn("DaVinci_Resolve_21.1_Linux.run -i", out)
        self.assertFalse((self.box / "extracted").exists())
        self.run_script("--skip-deps", "-y", archive)
        self.assertTrue((self.box / "extracted").exists())
        self.assertEqual((self.box / "installed").read_text(), "1 -i\n")

    def test_r15_dry_run_reports_unusable_archives(self):
        self.run_script("--dry-run", "--skip-deps", self.zip_installer("a/b/too-deep.run"), rc=1)
        broken = self.put(self.box / "DaVinci_Resolve_1_Linux.zip", "not a zip")
        self.run_script("--dry-run", "--skip-deps", broken, rc=1)


class English(Base, unittest.TestCase):
    script = "resolve-setup.sh"
    msg = {
        "moved": "moved: lib",
        "linked": "All libraries found",
        "environment": "environment reached the running process",
        "process": "Running process",
        "not_running": "Resolve is not running right now",
        "platform": "Rusticl platform present",
        "no_image": "No Rusticl device reports image support",
    }


class German(Base, unittest.TestCase):
    script = "resolve-setup.de.sh"
    msg = {
        "moved": "verschoben: lib",
        "linked": "Alle Bibliotheken gefunden",
        "environment": "Umgebung ist im laufenden Prozess angekommen",
        "process": "Laufender Prozess",
        "not_running": "Resolve laeuft gerade nicht",
        "platform": "Rusticl-Plattform vorhanden",
        "no_image": "Kein Rusticl-Geraet meldet Image support",
    }


if __name__ == "__main__":
    if os.geteuid() == 0:
        raise SystemExit("Run as a normal user, the scripts refuse to run as root.")
    unittest.main()
