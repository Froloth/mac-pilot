# Continue after a refusal

Check `structuredContent.effect` and `recovery.action`. Text-only hosts can follow the first text block. An unsuccessful retry does not establish whether the original action worked. Preserve the user's goal and the last confirmed step.

| Action | What to do |
| --- | --- |
| `inspect` | Read once when safe. For `foreground_readback_required`, use the same connection and window with no `query`. For `resource_busy`, wait for the owner to finish before checking state. |
| `correct_request` | Only after a reversible action demonstrably failed, supply distinct `expected` and `observed` results and a current receipt as described in [apps](apps.md). Never fabricate a difference. |
| `reconcile` | Check actual effects and completed steps. Never replay a batch, an uncertain submission or a payment. Never repeat input just to obtain a receipt. |
| `ask_user` | Explain what is pending, where to act, how to signal completion, and what you will resume. Offer available choices from `guidance`. |
| `stop`, unknown or repeated refusal | Explain what remains. Stop automatic retries. Respect a denial, cancellation or expired approval without another prompt or workaround. |

## Hand the step to the user

Authentication requires the same handoff even when no tool failed. Avoid probing a password field or opening saved credentials. End any focus chain you own. Tell the user to complete the step in the app and keep secrets out of chat. For a remote user, check whether they can see and control that Mac. If they cannot, offer to pause. Start [Tutor](tutor.md) only when the user chooses guidance and it is available. It raises a window on that Mac. For missing Accessibility permission use the supplied settings instructions.

Example: “Chrome에서 직접 로그인해 주세요. 비밀번호나 인증 코드는 채팅에 보내지 마세요. Mac 화면에서 안내를 보려면 ‘안내’, 로그인하셨으면 ‘완료’라고 알려 주세요. 지금 원격으로 조작하기 어렵다면 보류할 수 있습니다.”

Respect `resume_when`. After confirmation, check a non-sensitive signal outside the protected surface using fresh state. Never read a protected value. A skipped step, a wait timeout or a dismissed guide does not prove success. If the result is unclear, ask about progress. Resume only the remaining work without reusing old element numbers, coordinates or receipts.
