# ChatGPT Web Skill Consumer — Code Collaboration

This thin repository maps one-to-one to `Skill-Code-Collaboration`. It may contain only ChatGPT Web host adapter metadata, central immutable snapshot references, Web selection, validation, and acceptance evidence for Skills owned by that source repository.

`Skill-Code-Collaboration/skills/<id>/**` remains the sole maintained Skill package source. This repository must not contain a copied or rewritten `SKILL.md`, independently editable source pin, or Skills from another source repository.

The fixed group allowlist contains only `write-copilot-implementation-prompt` and is declared in `catalog/group-selection.json`. `capture-private-course-knowledge`, `review-agent-skills`, all other Code Collaboration Skills, Atlassian Skills and Darktide Skills are out of scope.

The selection file distinguishes the immutable current production authority from the unmerged SYP-221 exploration candidate. It does not maintain a source pin: the source revision must be resolved from the selected central Lock. Only an approved and merged central full SHA can become a production Web selection. The current candidate has not been installed or accepted in ChatGPT Web, so this repository is a Git-managed candidate boundary rather than evidence of Web or production success.
