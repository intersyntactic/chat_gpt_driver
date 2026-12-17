/// Asks the model through a ChatGPT plan's Responses API, writing every
/// byte the model sees. Holds each plan's credential, and refreshes it, so no
/// loop or record ever sees one.
library;

export 'src/chat_gpt_driver.dart' show ChatGptDriver;
export 'src/chat_gpt_plans.dart' show ChatGptPlans;
export 'src/plan_socket.dart' show ConnectsSocket, connectDirectly;
export 'src/credential.dart' show ChatGptOAuthCredential, Credential;
export 'src/logbook_model_calls.dart'
    show
        GetsEntry,
        chatGptDriver,
        ModelCallTakeEntries,
        ModelCallToTake,
        askAsAllowed,
        maxTexts,
        readModelRequestTexts,
        retryingBriefFailures,
        takeLoopOfAllowedModelCalls;
export 'src/openai_accounts.dart'
    show TokenRefused, TokenReply, Tokens, openAiResource, requestTokens;
export 'src/socket_answer.dart'
    show OutcomeLine, ReplyPieceLine, SocketAnswerLine;
export 'src/credential_file.dart'
    show AccessToken, RefreshesTokens, CredentialFile, refreshAtOpenAi;
