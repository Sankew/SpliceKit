import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]


class PatcherResourceTests(unittest.TestCase):
    def test_default_build_links_the_mixer_as_one_translation_unit(self):
        build = subprocess.check_output(["make", "-f", "Scripts/Makefile", "-Bn", "all"],
                                        cwd=ROOT, text=True)
        self.assertEqual(build.count(" -c Sources/RolesBasedMixer/"), 1)
        self.assertIn(" -c Sources/RolesBasedMixer/RoleBus.m ", build)
        commands = build.replace("\\\n", " ").splitlines()
        link = next(line for line in commands if line.endswith(" -o build/SpliceKit"))
        self.assertIn(" build/obj/RolesBasedMixer/RoleBus.o ", link)
        self.assertIn(" -framework CoreMIDI ", link)

    def test_incremental_build_replaces_transcriber_sources_and_signs_the_bundled_binaries(self):
        with tempfile.TemporaryDirectory(prefix="SpliceKit resources ") as temp:
            checkout = Path(temp) / "checkout"
            checkout.mkdir()
            (checkout / "Lua Scripts").symlink_to(ROOT / "Lua Scripts", target_is_directory=True)
            (checkout / "Scripts").symlink_to(ROOT / "Scripts", target_is_directory=True)
            (checkout / "Sources").symlink_to(ROOT / "Sources", target_is_directory=True)
            subprocess.run(["make", "-f", "Scripts/Makefile", "mixer-resources"], cwd=checkout, check=True)
            project = checkout / "Patcher"
            project.mkdir()
            (project / "SpliceKit").symlink_to(ROOT / "Patcher/SpliceKit", target_is_directory=True)
            project_file = ROOT / "Patcher/SpliceKit.xcodeproj/project.pbxproj"
            plist = subprocess.check_output(["plutil", "-convert", "xml1", "-o", "-", project_file])
            phases = plistlib.loads(plist)["objects"].values()
            bundle_phase = next(phase["shellScript"] for phase in phases
                                if phase.get("name") == "Bundle SpliceKit Resources")

            products = Path(temp) / "products"
            prebuilt = products / "SpliceKit_prebuilt"
            prebuilt.mkdir(parents=True)
            mcp = prebuilt / "mcp"
            mcp.mkdir()
            executable = Path(temp) / "fixture"
            source = Path(temp) / "fixture.c"
            source.write_text("int main(void) { return 0; }\n")
            subprocess.run(["xcrun", "clang", "-arch", "arm64", "-arch", "x86_64",
                            source, "-o", executable], check=True)
            (mcp / "Catalog.json").write_text("{}")
            shutil.copy2(executable, mcp / "splicekit-mcp")
            tools = ("beat-detector", "silence-detector", "structure-analyzer", "SpliceKitMixer")
            for name in ("SpliceKit", *tools):
                shutil.copy2(executable, prebuilt / name)
            lua_license = prebuilt / "Lua-LICENSE.txt"
            lua_license.write_text("License supplied by the Lua source archive.\n")
            transcribers = ("parakeet-transcriber", "whisper-transcriber")
            for name in transcribers:
                package = checkout / "Tools" / name
                package.mkdir(parents=True)
                (package / "Package.swift").write_text(name)

            # Release only asks SwiftPM for the product directories here. Use
            # the same local universal fixtures without resolving any packages.
            swift = Path(temp) / "swift"
            swift.write_text(
                '#!/bin/bash\n'
                '[[ "$1" == build && "$2" == --package-path && "${!#}" == --show-bin-path ]] || exit 64\n'
                'printf "%s/.build/release\\n" "$3"\n'
            )
            swift.chmod(0o755)

            def bundle(signing_allowed, configuration="Debug", action="build", helper_archs=""):
                subprocess.run(
                    ["bash", "-c", bundle_phase],
                    env={**os.environ, "PATH": temp + os.pathsep + os.environ["PATH"],
                         "PROJECT_DIR": str(project), "ACTION": action,
                         "BUILT_PRODUCTS_DIR": str(products), "PRODUCT_NAME": "SpliceKit",
                         "CONFIGURATION": configuration, "CODE_SIGNING_ALLOWED": signing_allowed,
                         "EXPANDED_CODE_SIGN_IDENTITY": "-", "HELPER_ARCHS": helper_archs},
                    check=True, capture_output=True, text=True,
                )

            resources = products / "SpliceKit.app/Contents/Resources"
            legacy_mcp = resources / "mcp"
            (legacy_mcp / "__pycache__").mkdir(parents=True)
            for stale in ("server.py", "otio_adapter.py", "requirements.txt", "__pycache__/server.pyc"):
                (legacy_mcp / stale).write_text("old build")
            stale_helper = resources / "tools/insert_dylib"
            stale_helper.parent.mkdir()
            stale_helper.write_text("old build")
            (prebuilt / "insert_dylib").write_text("old build")
            mixer = resources / "RolesBasedMixer"
            mixer.mkdir()
            (mixer / "stale").write_text("old build")
            bundle("NO")
            source = ROOT / "Sources/RolesBasedMixer"
            expected = {source / "LICENSE", source / "manual/index.html", source / "manual/hardware.html",
                        *(source / "manual/img").glob("*.jpg")}
            self.assertEqual({f.relative_to(mixer) for f in mixer.rglob("*") if f.is_file()},
                             {f.relative_to(source) for f in expected})
            for item in expected:
                self.assertEqual((mixer / item.relative_to(source)).read_bytes(), item.read_bytes())
            self.assertFalse(stale_helper.exists())
            self.assertEqual((resources / "developer-tools.sh").read_bytes(),
                             (ROOT / "Scripts/developer-tools.sh").read_bytes())
            tool = resources / "tools/whisper-transcriber"
            self.assertTrue((tool / "Package.swift").is_file())
            self.assertTrue((resources / "tools/beat-detector").is_file())
            self.assertEqual({item.name for item in legacy_mcp.iterdir()}, {"splicekit-mcp", "Catalog.json"})
            for name in ("splicekit-mcp", "Catalog.json"):
                self.assertEqual((resources / "mcp" / name).read_bytes(), (mcp / name).read_bytes())
            for relative in ("examples/audio_ducking.lua", "lib/skutil.lua",
                             "examples/audio_ducking_4_1.lua", "lib/skducking_4_1.lua"):
                self.assertEqual((resources / "Scripts/lua" / relative).read_bytes(),
                                 (ROOT / "Lua Scripts" / relative).read_bytes())
            self.assertEqual((resources / lua_license.name).read_bytes(), lua_license.read_bytes())
            self.assertEqual((resources / "entitlements.plist").read_bytes(),
                             (project / "SpliceKit/Resources/entitlements.plist").read_bytes())

            for name in transcribers:
                release = checkout / "Tools" / name / ".build/release"
                release.mkdir(parents=True)
                shutil.copy2(executable, release / name)
            assets = checkout / "Tools/whisper-transcriber/.build/release/Tokenizer.bundle"
            assets.mkdir()
            (assets / "tokens.json").write_text("[]")
            local_helper = checkout / "build/insert_dylib"
            shutil.copy2(executable, local_helper)
            bundled_tools = resources / "tools"
            binaries = [resources / "SpliceKit", resources / "mcp/splicekit-mcp"]
            binaries.extend(bundled_tools / name for name in (*tools, *transcribers))

            # Reuse the same product so the signed Debug helper is already
            # present when Release runs with a valid ignored checkout helper.
            for configuration, action, signing, include_helper in (
                ("Debug", "build", "YES", True),
                ("Release", "build", "YES", False),
                ("Release", "install", "NO", False),
                ("Debug", "install", "NO", False),
            ):
                with self.subTest(configuration=configuration, action=action):
                    if action == "install":
                        local_helper.write_text("stale local build")
                        stale_helper.symlink_to(local_helper)
                    shutil.copy2(executable, bundled_tools / "old-setup-tool")
                    shutil.copy2(executable, legacy_mcp / "old-server")
                    original = local_helper.read_bytes()
                    bundle(signing, configuration, action)
                    self.assertEqual(local_helper.read_bytes(), original)
                    expected = {*tools, *transcribers, "Tokenizer.bundle"}
                    if include_helper:
                        expected.add("insert_dylib")
                    self.assertEqual({item.name for item in bundled_tools.iterdir()}, expected)
                    self.assertEqual({item.name for item in legacy_mcp.iterdir()}, {"splicekit-mcp", "Catalog.json"})
                    self.assertEqual((bundled_tools / "Tokenizer.bundle/tokens.json").read_text(), "[]")
                    self.assertEqual((resources / "developer-tools.sh").read_bytes(),
                                     (ROOT / "Scripts/developer-tools.sh").read_bytes())
                    if signing == "YES":
                        self.assert_hardened(binaries + ([stale_helper] if include_helper else []))

            thin = Path(temp) / "thin"
            subprocess.run(["lipo", executable, "-thin", "arm64", "-output", thin], check=True)
            shutil.copy2(thin, checkout / "Tools/whisper-transcriber/.build/release/whisper-transcriber")
            bundle("NO", "Release", "build", "arm64")
            for action, archs in (("build", ""), ("install", "arm64")):
                with self.subTest(action=action, archs=archs), self.assertRaises(subprocess.CalledProcessError):
                    bundle("NO", "Release", action, archs)

    def test_helpers_are_universal_unless_a_local_build_opts_out(self):
        project_file = ROOT / "Patcher/SpliceKit.xcodeproj/project.pbxproj"
        plist = subprocess.check_output(["plutil", "-convert", "xml1", "-o", "-", project_file])
        phases = [phase["shellScript"] for phase in plistlib.loads(plist)["objects"].values()
                  if phase.get("isa") == "PBXShellScriptBuildPhase"]
        build_phase = next(script for script in phases if "mcp-server" in script)
        with tempfile.TemporaryDirectory(prefix="SpliceKit archs ") as temp:
            # Stop at the first copy: only the architectures requested before it matter.
            for name in ("make", "swift"):
                stub = Path(temp) / name
                stub.write_text(f'#!/bin/bash\nprintf "%s\\n" "{name} $*" >> "$LOG"\n')
                stub.chmod(0o755)
            both, arm = "--arch arm64 --arch x86_64", "--arch arm64"
            for setting, action, flags in (("", "build", both), ("arm64", "build", arm), ("arm64", "install", both)):
                with self.subTest(setting=setting, action=action):
                    log = Path(temp) / "log"
                    log.write_text("")
                    subprocess.run(["bash", "-c", build_phase], capture_output=True, env={
                        **os.environ, "PATH": temp + os.pathsep + os.environ["PATH"], "LOG": str(log),
                        "PROJECT_DIR": temp, "BUILT_PRODUCTS_DIR": temp, "CONFIGURATION": "Release",
                        "MARKETING_VERSION": "1", "ACTION": action, "HELPER_ARCHS": setting})
                    make, *packages = log.read_text().splitlines()
                    self.assertIn(f"HELPER_ARCHS={flags.replace('--arch ', '')} ", make)
                    self.assertEqual(len(packages), 2)
                    for package in packages:
                        self.assertIn(f"--configuration release {flags} --only-use", package)

    def test_switching_helper_architectures_never_reuses_the_other_server(self):
        with tempfile.TemporaryDirectory(prefix="SpliceKit archs ") as temp:
            for name in ("Scripts", "MCP"):
                (Path(temp) / name).symlink_to(ROOT / name, target_is_directory=True)
            # Stands in for SwiftPM: the "binary" records the slices it was asked for.
            swift = Path(temp) / "swift"
            swift.write_text('#!/bin/bash\nif [[ "${!#}" == --show-bin-path ]]; then echo "$PWD/products"; exit; fi\n'
                             'mkdir -p products; echo run >> runs; grep -oE "(arm64|x86_64)" <<< "$*" | xargs > products/splicekit-mcp\n')
            swift.chmod(0o755)
            environment = {**os.environ, "PATH": temp + os.pathsep + os.environ["PATH"]}
            environment.pop("HELPER_ARCHS", None)
            for setting in ("arm64", "", "arm64", "arm64 x86_64"):
                with self.subTest(setting=setting):
                    subprocess.run(["make", "-f", "Scripts/Makefile", f"HELPER_ARCHS={setting}", "mcp-server"],
                                   cwd=temp, env=environment, check=True, capture_output=True)
                    self.assertEqual((Path(temp) / "build/mcp/splicekit-mcp").read_text().strip(),
                                     setting or "arm64 x86_64")
            self.assertEqual((Path(temp) / "runs").read_text().count("run"), 2)

    def assert_hardened(self, binaries):
        for binary in binaries:
            for arch in ("arm64", "x86_64"):
                with self.subTest(binary=binary.name, arch=arch):
                    signature = subprocess.run(
                        ["codesign", "--display", "--verbose=4", "--arch", arch, binary],
                        check=True, capture_output=True, text=True,
                    )
                    self.assertRegex(signature.stderr, r"flags=[^\n]*\bruntime\b")
