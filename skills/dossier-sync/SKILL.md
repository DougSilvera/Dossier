---
name: dossier-sync
description: Run Sync-Dossier for the firm-account homes.
disable-model-invocation: true
allowed-tools: Bash({{sync-command}})
---

<!-- managed by dossier -->

```!
{{sync-command}}
```

Relay the output above verbatim and run nothing else. Enterprise-seat homes are not touched from a session; the user runs Sync-Dossier from their own terminal for those.
