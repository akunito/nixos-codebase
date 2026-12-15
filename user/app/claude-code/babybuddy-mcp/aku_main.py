# Entry point of our babybuddy-mcp build (AINF-578 phase 5): upstream's server plus our evolution tools.
# Launched as `python -m babybuddy_mcp.aku_main`; upstream's __main__.main() is guarded by __name__, safe to import.
from . import aku_evolution
from .__main__ import main
from .server import mcp

mcp.mount(aku_evolution.mcp, namespace="evolution")

if __name__ == "__main__":
    main()
