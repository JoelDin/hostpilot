"""A tiny sliding-window rate limiter (tool invocations must be rate limited)."""

from __future__ import annotations

import time
from collections import deque
from collections.abc import Callable

from mcp.server.mcpserver.exceptions import ToolError

# Per server process. Plenty for a human-driven session; stops a looping model, and keeps it from
# flooding the token store with plans.
MAX_CLI_RUNS_PER_MINUTE = 600
MAX_WRITE_CALLS_PER_MINUTE = 30


class RateLimiter:
    """Allow at most ``limit`` events per ``window`` seconds."""

    def __init__(self, limit: int, window: float, clock: Callable[[], float] = time.monotonic) -> None:
        self.limit = limit
        self.window = window
        self.clock = clock
        self._events: deque[float] = deque()

    def _expire(self, now: float) -> None:
        while self._events and now - self._events[0] >= self.window:
            self._events.popleft()

    def available(self) -> bool:
        """Whether :meth:`acquire` would succeed now (records nothing)."""
        self._expire(self.clock())
        return len(self._events) < self.limit

    def acquire(self, what: str) -> None:
        """Record one event or raise :class:`ToolError` when over the limit."""
        now = self.clock()
        self._expire(now)
        if len(self._events) >= self.limit:
            wait = self.window - (now - self._events[0]) if self._events else self.window
            raise ToolError(
                f"rate limit: at most {self.limit} {what} per {self.window:.0f}s on this server; "
                f"try again in {wait:.0f}s"
            )
        self._events.append(now)
