"""Exercise only the deployment lock and recovery guards in a disposable home."""
import importlib.util
from pathlib import Path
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
    if action not in ("hold", "check"):
        raise ValueError(action)

    phase = "lock"
    try:
        with deploy.install_lock(parent) as verify:
            verify()
            phase = "recovery"
            deploy.check_pending(parent)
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
