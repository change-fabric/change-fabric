# Authoring explainer.json

You write claims. The scripts write everything else.

## Shape

```json
{
  "schema": 1,
  "source": { "kind": "plan", "plan_dir": "~/...", "plan_digest": "sha256:..." },
  "audience": "technical",
  "title": "...",
  "slides": [
    {
      "id": "s1",
      "kind": "title|claims|diagram|chart|sources",
      "heading": "...",
      "claims": [ { "text": "...", "kind": "fact", "sources": [ "plan.md#decisions:L15-L28" ] } ],
      "visual": "diagrams/architecture.svg"
    }
  ],
  "quiz": [ { "q": "...", "answer": "...", "source": "plan.md#decisions:L20", "explain": "...", "slide": "s3" } ]
}
```

`source` is copied from `sources.json`: `kind` and `plan_digest` for a plan, `kind`, `base` and `head` for a PR or range. A mismatch fails the check, which means the source moved since you ran sources.

## Trace forms

Only two are accepted.

1. Plan: `plan.md#<heading-slug>:L<a>[-L<b>]`. The slug is the heading's GitHub anchor as listed in `sources.json`, and the lines must sit inside that heading's span.
2. Code, for a PR or range: `<path>:<line>[-<line>]@<sha>`. A line you cite as added or changed uses the new path at the head sha. A line you cite as removed uses the old path at the base sha. The lines must sit inside a span listed for that file in `sources.json`. A renamed file has both paths.

A plan deck cannot cite code and a PR deck cannot cite plan headings.

## Fact or assumption

A claim is a `fact` when the cited line states it. A claim is an `assumption` when you are inferring, estimating or generalizing from the cited line; cite the line that prompted it. Assumptions render in muted italics, so a reader can see what is solid. When unsure, mark it an assumption. Never launder a guess as a fact by citing a nearby line.

## Writing a claim

1. One claim, one idea, one sentence. Cut a claim that needs two traces to stand up unless both lines say it together.
2. Say what is settled, not what is likely. Use the Decisions section for what is binding and the Phases for what happens in what order.
3. Put numbers in the claim and the line number in the trace. Do not round a number the source states exactly.
4. A slide cites at least one trace. A title slide may cite the plan's top heading.
5. Visuals (plan sources only): `visual` is a path under the plan dir that `sources.json` lists (a cf:diagram or cf:chart SVG). It is embedded as is, after a safety pass that rejects scripts and external references. Do not redraw it.
6. The sources slide is last and has only a heading; the renderer fills it with every footnote and its trace.

## Length

At most 10 slides, at most 600 visible words across headings, claim text and SVG text, not counting the sources slide. Cut before you compress.

## Quiz (plan sources only)

Five questions, each keyed to a line in the Decisions or Phases section. Scenario questions are allowed within the five ("if phase 4 lands before phase 2, what breaks"), each still keyed to a Decisions or Phases line. A deck with no quiz is valid.

Each item also needs `explain`, one line on why the answer holds, and `slide`, the id of a content slide that cites the item's `source` trace; the check fails either one missing or a slide that does not cite the trace. The self-check offers the answer plus up to three other quiz answers as choices; set `choices` (2 to 4 options, the answer among them) for sharper distractors.
