# ChatGPT Web Skill Consumer — Code Collaboration

This thin repository maps one-to-one to `Skill-Code-Collaboration`. It contains ChatGPT Web consumer metadata and local package/readback validation for Skills owned by that source repository.

`Skill-Code-Collaboration/skills/<id>/**` remains the sole maintained Skill package source. This repository must not contain a copied or rewritten `SKILL.md`, independently editable source pin, or Skills from another source repository.

The fixed group allowlist contains only `write-copilot-implementation-prompt` and is declared in `catalog/group-selection.json`. `capture-private-course-knowledge`, `review-agent-skills`, all other Code Collaboration Skills, Atlassian Skills and Darktide Skills are out of scope.

The consumer keeps no separately maintained source pin. The builder supports two explicit source authorities: the legacy central-Lock mode resolves the revision from the selected central commit, while source-delivery mode consumes one caller-supplied immutable JSON record. The latter is useful when a source revision has been delivered through the normal source review and merge process but the central bulk Lock has not yet been refreshed. It validates the selected repository, full commit, canonical Skill path, archive and content hashes, and the active Windows-compatible profile metadata inside that same source archive. It never falls back to the central Lock.

For source-delivery mode, the JSON object has exactly these fields: schemaVersion (currently 1), repository, commit, skillId, sourcePath, archiveSha256, and contentSha256. Pass the JSON file with -SourceDeliveryPath; an optional -SourceArchivePath supplies the codeload ZIP, otherwise the builder downloads the archive for the recorded commit.

```powershell
pwsh -File .\scripts\build-code-web-package.ps1 -SourceDeliveryPath .\source-delivery.json -OutputDirectory .\out -SourceArchivePath .\source.codeload.zip
```

Earlier Web pilot evidence remains on its separate historical branch and does not select production source bytes.

An earlier Web pilot demonstrated the selected Skill in that host and recorded the installed export inventory. Those observations describe that pilot's projection and are not a maintained source package or a claim that the current local roundtrip exercises the live Web host.

Git commits are the version-history and rollback authority. scripts/build-code-web-package.ps1 reads the exact selected source revision from the chosen authority, verifies the matching archive and Skill content hashes, writes a deterministic upload ZIP, installs it into a fresh temporary local directory, and computes readback hashes from files read back from disk. The manifest identifies central-lock or source-delivery mode and includes central authority details only for central-Lock mode. It refuses an existing output directory and removes only its own incomplete staging directory. The manifest marks live Web upload/export verification as false: this command validates the local filesystem roundtrip only.
