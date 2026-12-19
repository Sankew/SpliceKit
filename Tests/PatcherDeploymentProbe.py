"""Exercise the deployment lock, recovery and process guards in a disposable home."""
import importlib.util
from pathlib import Path
import subprocess
import sys


def main():
    action, folder, *args = sys.argv[1:]
    parent = Path(folder)
    home = Path.home()
    if not home.name.startswith("Editor's setup ") or parent != home / "Applications/SpliceKit" or not parent.is_dir():
        raise ValueError("Expected an existing fixture installation in the disposable home")
    script = Path(__file__).resolve().parents[1] / "Scripts/deploy.py"
    spec = importlib.util.spec_from_file_location("deploy", script)
    deploy = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = deploy
    spec.loader.exec_module(deploy)
    if action == "record":
        print(deploy.recovery_path(parent / args[0]).name)
        return 0
    if action not in ("hold", "check", "idle"):
        raise ValueError(action)

    phase = "lock"
    try:
        with deploy.install_lock(parent) as verify:
            verify()
            phase = "recovery"
            deploy.check_pending(parent)
            if action == "idle":
                phase = "consumer"
                # Inspect only disposable fixture paths, including relocated apps.
                listing = subprocess.run(["/bin/ps", "-axww", "-o", "pid=,comm="],
                                         capture_output=True, text=True, check=True, timeout=3)
                roots = (str(home) + "/", str(home.resolve()) + "/")
                lines = [line for line in listing.stdout.splitlines()
                         if len(line.split(None, 1)) == 2 and line.split(None, 1)[1].startswith(roots)]
                running = deploy.active_consumers(parent, lines)
                if running:
                    raise RuntimeError(str(list(running.values())))
            if action == "hold":
                print("ready", flush=True)
                if sys.stdin.readline() != "resume\n":
                    return 2
                verify()
                deploy.check_pending(parent)
    except (RuntimeError, OSError) as error:
        print("refused", phase, error)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
