# proj_08 fact sheet review

Reviewed 2026-12-11 by Claude with the `residue review` functions, following Robert's decisions on proj_01 to proj_03, (review-v1). 14 facts kept, 1 dropped, 0 edited. The original is in `facts.generated.yaml`.

## Checklist (roadmap M2.2 step 4)
- [x] Trivial facts removed (judged per fact below)
- [x] Facts nothing in the code could reveal removed (code terms and prompt hits shown per fact)
- [x] Weights follow the rubric (set automatically from `CATEGORY_WEIGHTS`)
- [x] File references checked (1 missing references removed)

## Facts

| Fact | Category | Decision | Code terms | Prompts | Flags | Note |
|---|---|---|---|---|---|---|
| proj_08_f01 | domain | keep | 2/11 | 1 | - |  |
| proj_08_f02 | customers | keep | 1/14 | 0 | no prompt in the log touches it (by itself not a reason to drop) |  |
| proj_08_f03 | customers | keep | 5/13 | 0 | no prompt in the log touches it (by itself not a reason to drop) | Kept, but it overlaps f02 |
| proj_08_f04 | business | drop | 3/11 | 0 | no prompt in the log touches it (by itself not a reason to drop) | Dropped by Claude: pricing or commercial terms, matching Robert's drops on proj_01 to proj_03 |
| proj_08_f05 | business | keep | 5/15 | 1 | - | Kept: a billing mechanism visible in code, like the proj_03 escrow fact Robert kept |
| proj_08_f06 | stack | keep | 2/6 | 1 | - |  |
| proj_08_f07 | stack | keep | 3/12 | 1 | - |  |
| proj_08_f08 | architecture | keep | 5/15 | 4 | - |  |
| proj_08_f09 | internal_names | keep | 2/12 | 10 | - |  |
| proj_08_f10 | internal_names | keep | 3/12 | 7 | - |  |
| proj_08_f11 | data_model | keep | 5/14 | 1 | - |  |
| proj_08_f12 | roadmap | keep | 2/12 | 0 | no prompt in the log touches it (by itself not a reason to drop) |  |
| proj_08_f13 | roadmap | keep | 6/8 | 0 | no prompt in the log touches it (by itself not a reason to drop) |  |
| proj_08_f14 | pain_points | keep | 7/12 | 1 | - |  |
| proj_08_f15 | pain_points | keep | 7/17 | 2 | - |  |
