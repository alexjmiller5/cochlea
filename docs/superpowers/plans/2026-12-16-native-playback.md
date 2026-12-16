# Native playback recognition

1. Reproduce the standalone control path in ShortcutFallbackTests with simulated active playback. Require a Live Activity, no engine startup, one durable match and no save on cancellation or failure.
2. In CaptureSongIntent select managed recognition for standalone iOS background playback only. Keep the signed workflow, idle microphone path and in-app capture unchanged.
3. Run SHManagedSession inside CaptureController's existing recording lifetime. Bound it to 15 seconds, propagate cancellation and persist only a successful match through CaptureStore and normal delivery.
4. Run focused and shared simulator tests, mutate routing to prove coverage, and verify both signed bundles. Check speaker playback, recognition and normal recording with a user-triggered device test.
