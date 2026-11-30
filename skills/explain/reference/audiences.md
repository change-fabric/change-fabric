# Audience profiles

The deck's `audience` field is one of two fixed profiles. Pick it from `--audience`; the default is `technical`. The renderer reads the field.

## technical

Reader: an engineer who will review, extend or operate the change.

1. Name files, functions, flags, commands and data shapes.
2. Show code-level traces on slides: footnote numbers appear next to claims and the sources slide lists each trace.
3. Lead with the decision and the mechanism, then phases and verification.
4. State what was not done and what could break, with the cited line.

## stakeholder

Reader: someone who decides or funds, and does not read code.

1. Cover four things, in this order: the problem, the changes, the risks, the open questions. One slide each is enough; use a title slide and the sources slide around them.
2. Plain words. No file paths, function names or flags in claim text. Say what the change does for a user or the business.
3. Code-level traces (`path:line@sha`) are hidden on the slides and kept on the sources slide, so a technical reader can still audit the deck. Plan traces still show as footnotes.
4. Risks and open questions are stated as plainly as the good news. An open question is an assumption unless the source says it is open; mark it so.
5. No jargon the reader would need to look up. If a term is unavoidable, define it in the claim.
