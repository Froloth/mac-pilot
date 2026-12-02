# Verify a change

1. State one behavior to check (differs before/after); ask if unclear.
2. Build per project instructions, then `sim-pilot launch --udid <UDID> --scheme "<s>" --reinstall` (else the old app runs).
3. Prepare data ([test-data](test-data.md)); confirm login first, else project account steps.
4. Navigate ([drive](drive.md)); capture `screenshot` (`sim-pilot logs` for log evidence).
5. Judge from `describe` label/value when possible (use `"tree":"full"` when collecting verification evidence). `decide` sends the screen to OpenAI: get user approval; probabilities are uncalibrated, confirm directly.
6. Report device, OS, scheme, screen path, evidence, verdict, and what was not verified.
