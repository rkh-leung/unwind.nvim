"""Compatibility entry point for existing Unwind MCP host configurations."""
from pathlib import Path
import runpy

if __name__ == "__main__":
    runpy.run_path(str(Path(__file__).resolve().parents[1] / "mcp/unwind/server.py"), run_name="__main__")
