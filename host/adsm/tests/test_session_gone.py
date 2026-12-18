"""A resume id the Claude adapter no longer holds.

The worker already knows how to recover — clear the session, open a new one,
resend the same prompt. It never ran, because the adapter does not say
"session not found": it reports a missing *resource* and names the session
only in the error payload. So the worker kept the dead id, every prompt in
that chat failed, and the device was left holding a raw JSON-RPC error.
"""

import unittest

from adsm.worker import _is_session_not_found

RESOURCE_NOT_FOUND = (
    "{'code': -32002, 'message': 'Resource not found', "
    "'data': {'sessionId': 'f0c0e7b1-0b1a-4d6b-9a6e-2b7c1f0a9d33'}}"
)


class SessionGoneTest(unittest.TestCase):
    def test_adapter_wording_counts(self) -> None:
        self.assertTrue(_is_session_not_found(RuntimeError(RESOURCE_NOT_FOUND)))

    def test_older_wordings_still_count(self) -> None:
        self.assertTrue(_is_session_not_found(RuntimeError("Session not found")))
        self.assertTrue(_is_session_not_found(RuntimeError("unknown session x")))
        self.assertTrue(
            _is_session_not_found(
                RuntimeError("{'code': -32603, 'message': 'session gone'}")
            )
        )

    def test_a_missing_file_is_not_a_missing_session(self) -> None:
        # -32002 is "resource not found" generally; only a session id means
        # the session is gone. Reopening the agent over a missing file would
        # throw away the conversation for nothing.
        self.assertFalse(
            _is_session_not_found(
                RuntimeError(
                    "{'code': -32002, 'message': 'Resource not found', "
                    "'data': {'uri': 'file:///tmp/x'}}"
                )
            )
        )

    def test_an_unrelated_failure_is_not(self) -> None:
        self.assertFalse(_is_session_not_found(RuntimeError("connection reset")))


if __name__ == "__main__":
    unittest.main()
