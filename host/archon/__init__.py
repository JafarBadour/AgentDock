"""Archon: the manager process that directs agents across hosts.

Archon never executes anything itself — every action goes through an agent it
commands. This package holds the state that makes it a daemon rather than a
chat: where its folder lives, the timers that wake it, and what it remembers.
"""

# The chat Archon itself holds. A reserved id rather than a schema column:
# only one Archon is active at a time, and moving hosts repoints its row. Kept
# in step with `kArchonChatId` in lib/data/models/archon_chat.dart — the host
# needs it to know whether Archon lives here, and which session a wake goes to.
CHAT_ID = "archon"
