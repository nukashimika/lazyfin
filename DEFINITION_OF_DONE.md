[#](#) Definition of Done

- Compiles with `-Wall -Werror` (C: `-Wall -Wextra -Werror`); relevant tests pass, each new one seen failing first.
- Reviewed by another agent.
- Acceptance criteria met, with the evidence written down as one of: compiles / tested on mocks / tested on a real server.
- Resource ownership and error handling checked (every FFmpeg allocation has one owner and one free).
- Docs updated.
- Scrum Master accepted the evidence. Playback is never claimed without having been run; limits of the
  environment (virtual display, silent sink, no real server) are stated.
