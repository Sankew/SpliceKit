"""Load the developer server offline without requiring the optional MCP SDK."""
import importlib.util
# Keep json loaded outside the module patch below. Python 3.13 resolves
# json.decoder.JSONDecodeError lazily from C. If patch.dict evicted json,
# that lookup would import a second class the server could not catch.
import json  # noqa: F401
import sys
import types
from pathlib import Path
from unittest.mock import patch


class FakeFastMCP:
    def __init__(self, name, instructions=""):
        self.name = name
        self.instructions = instructions
        self.tools = []
        self.resources = []
        self.prompts = []

    def tool(self, annotations=None):
        def decorator(func):
            self.tools.append(
                {
                    "name": func.__name__,
                    "annotations": dict(annotations or {}),
                    "func": func,
                }
            )
            return func

        return decorator

    def resource(self, uri, **kwargs):
        def decorator(func):
            self.resources.append({"uri": uri, "func": func, **kwargs})
            return func
        return decorator

    def prompt(self, **kwargs):
        def decorator(func):
            self.prompts.append({"func": func, **kwargs})
            return func
        return decorator


def load_server_module():
    repo_root = Path(__file__).resolve().parents[1]
    module_path = repo_root / "MCP" / "server.py"

    fake_mcp = types.ModuleType("mcp")
    fake_mcp_server = types.ModuleType("mcp.server")
    fake_fastmcp = types.ModuleType("mcp.server.fastmcp")
    fake_fastmcp.FastMCP = FakeFastMCP

    injected_modules = {
        "mcp": fake_mcp,
        "mcp.server": fake_mcp_server,
        "mcp.server.fastmcp": fake_fastmcp,
    }
    with patch.dict(sys.modules, injected_modules), patch("socket.socket.connect", side_effect=ConnectionRefusedError) as connect:
        spec = importlib.util.spec_from_file_location("splicekit_mcp_server_under_test", module_path)
        module = importlib.util.module_from_spec(spec)
        assert spec.loader is not None
        spec.loader.exec_module(module)
        connect.assert_not_called()
        return module
