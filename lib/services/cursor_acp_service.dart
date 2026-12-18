/// Was the direct ACP client (`cursor-agent acp` on an SSH exec channel).
///
/// That transport had no production callers: every chat goes through ADSM
/// ([AdsmSession]), which survives SSH drops and replays what the agent
/// produced while the phone was away. The direct one also put the provider API
/// key on the remote command line. It was deleted in 0.7.20.
///
/// What is left is the vocabulary both transports shared, now in
/// `data/models/acp_update.dart`. This file re-exports it so the ~20 existing
/// `import 'cursor_acp_service.dart'` lines keep working.
library;

export '../data/models/acp_update.dart';
