# ChatGPT Web Skill Consumer — Code Collaboration

This thin repository maps one-to-one to `Skill-Code-Collaboration`. It contains ChatGPT Web consumer metadata and local package/readback validation for Skills owned by that source repository.

`Skill-Code-Collaboration/skills/<id>/**` remains the sole maintained Skill package source. This repository must not contain a copied or rewritten `SKILL.md`, independently editable source pin, or Skills from another source repository.

The fixed group allowlist contains only `write-copilot-implementation-prompt` and is declared in `catalog/group-selection.json`. `capture-private-course-knowledge`, `review-agent-skills`, all other Code Collaboration Skills, Atlassian Skills and Darktide Skills are out of scope.

The selection records the merged central full commit as its immutable production authority and does not maintain a separate source pin. The builder resolves the source revision only from that commit's Catalog, source pins and Lock. Earlier Web pilot evidence remains on its separate historical branch and does not select production source bytes.

An earlier Web pilot demonstrated the selected Skill in that host and recorded the installed export inventory. Those observations describe that pilot's projection and are not a maintained source package or a claim that the current local roundtrip exercises the live Web host.

Git commits and the central Lock are the version-history and rollback authority. `scripts/build-code-web-package.ps1` reads the exact selected central commit, verifies the matching source archive and content hashes, writes a deterministic upload ZIP, installs it into a fresh temporary local directory, and computes readback hashes from files read back from disk. It refuses an existing output directory and removes only its own incomplete staging directory. The manifest marks live Web upload/export verification as false: this command validates the local filesystem roundtrip only.
