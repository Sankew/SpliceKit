"""One connection per live test call. Ignore events and unrelated replies."""
import json
import socket


def rpc(method, params=None, timeout=10):
    request = {"jsonrpc": "2.0", "method": method, "id": 1, "params": params or {}}
    with socket.create_connection(("127.0.0.1", 9876), timeout=timeout) as sock:
        sock.sendall((json.dumps(request) + "\n").encode())
        with sock.makefile("rb") as stream:
            for line in stream:
                response = json.loads(line)
                if response.get("id") == request["id"]:
                    if "result" not in response and "error" not in response:
                        raise ValueError(f"Missing bridge result for {method}")
                    return response
    raise ConnectionError(f"Bridge closed before replying to {method}")


def checked_result(response):
    result = response.get("result", response)
    if not isinstance(result, dict) or result.get("error") or result.get("status") == "failed":
        raise RuntimeError(f"Bridge call failed: {result}")
    return result
