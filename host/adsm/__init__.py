"""ADSM — the session manager, host control plane for durable ACP agents."""

# One version number, not two. This used to be a hand-written "0.4.20" that
# nothing read and nobody bumped, so anyone who trusted it was told the host
# ran a daemon three minor versions behind `protocol.VERSION`. Re-export the
# real one: `protocol` imports only the stdlib, so there is no cycle and no
# import cost worth avoiding.
from .protocol import VERSION as __version__

__all__ = ["__version__"]
