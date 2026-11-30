# Bundled managed content in solution upgrades

Scope: clarify that the existing solution update includes any bundled managed agents/skills. Preserve all release selection, backup flags, image verification, ordering, failure recovery and operator behavior. No new update command, registry consumer, skill prompt, skill-specific approval or deployment setting.

Implementation: print the exact selected solution version and managed-content scope after manifest/pending-version validation, before cleanup, candidate pulls or maintenance. Existing administrator invocation authorizes the solution operation. No extra confirmation prompt is added. The application owns protected definitions, tenant context, permissions and package integrity; the installer continues selecting immutable paired images.

Authorization/lifecycle: host administrator CLI only; no new customer resource, privilege, grant, database/store or retention policy. No volume migration or deletion. Unrelated existing untracked .DS_Store files are preserved. No install, deployment, image publication or hosted CI is authorized or performed by these local checks.

Verification: extend the existing disposable lifecycle CLI test with observed version/scope output, while preserving its existing service ordering, failure, backup and recovery assertions. Run shell syntax, release resolver, helper and isolated lifecycle checks. Review and PR creation remain pending.

Local closeout: shell syntax, release resolver, operations helper and complete release lifecycle tests passed in an isolated Ubuntu 24.04 container with stubbed Docker/AWS transports. Two independent read-only reviews found no actionable issues. No customer deployment or hosted CI was run. Autoreview/security validation and PR publication remain pending.
