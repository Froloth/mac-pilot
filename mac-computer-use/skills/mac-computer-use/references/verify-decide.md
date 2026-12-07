# decide and verify (OpenAI Decisions)

Optional paths; not needed for local AX/HID inspection. Model: `gpt-6-luna` (only supported).

- `decide` with `questions` and `app`, `page`, or `text`. `source:"picture"` sends an image; `tree` (default) sends accessibility/page text. `pick` suggests an interactive element.
- Add `verify` to `act` or supported `browser` actions to check the result. If verification is uncertain or fails, the action result and tree/page stay available.
- Probabilities are uncalibrated: inspect the returned tree, page or screenshot before treating a judgment as fact. Incomplete input is uncertain. Re-read before reusing element numbers.
- **Privacy:** window and page evidence is sent to OpenAI. Get the user's authorization first, especially for sensitive data. Connection checks send synthetic text only, no screen data.
- Failure: check key, account access, network, reported error; verify with the tree/page instead. If `verify` returns `Verify failed: <reason>`, check a screenshot or the tree directly.

## Settings and key
- Menu bar **설정…**, or **판단 API 설정…** from a device/toolbar menu: saves model and API key in Keychain; connection test uses synthetic text only and shows request URL/JSON body, validated response and elapsed time, or the failure/cancellation. Reports exclude API keys and Authorization headers and stay in memory. The test uses saved settings: save edits first.
- Or set `OPENAI_API_KEY` in the MCP session or daemon environment. Precedence: Keychain, MCP session, daemon environment. The menu bar uses the daemon context, never a connected client's key.
- A saved model beats `MAC_CU_DECISION_MODEL` (session and daemon).
