# Release antivirus scan (manual step, required per release)

Every published `Windows-Update-Explainer.exe` build **must be scanned and the result recorded here** before (or immediately after) it goes out. This exists so that detection counts are *measured*, never guessed: nothing may be claimed to "reduce detections" without a before/after entry in the table below.

## How to scan a release

1. Download the exact build that is (or will be) on the `latest` release, e.g. `https://github.com/m-faccin/Windows-Update-Explainer/releases/latest/download/Windows-Update-Explainer.exe`.
2. Upload it to [VirusTotal](https://www.virustotal.com) (the public web UI is fine; a private account avoids making the sample publicly searchable). Record:
   - the file SHA-256,
   - the detection ratio (e.g. `4/72`) *and* which engines flag it (names help spot heuristics like `PS2EXE`, `Krypt`, `PUA`),
   - the VirusTotal permalink.
3. Add a row to the table below in the same PR/commit that publishes (or announces) the build.
4. If the ratio is materially worse than the previous build, investigate before promoting: compare engine names, then measure the candidate mitigations listed below — do not apply one and assume it helped.

Optional automation (not wired yet, add only if you accept the terms): a `VIRUSTOTAL_API_KEY` secret and a guarded step in `release.yml` that uploads the EXE via the VirusTotal v3 API and comments the permalink on the release. Manual recording is the minimum required.

## Recorded results

| App version | SHA-256 (first 12) | Date | Engine detections | VT permalink | Notes |
|---|---|---|---|---|---|
| 2.6.0 | _not recorded yet_ | — | — | — | scan pending (step introduced after this release) |

## Measured-vs-proposed mitigations

These are **proposals only** — none is applied until a before/after scan pair shows it actually reduces detections:

1. **Ship the feature DB next to the EXE instead of embedding it as base64.** The PS2EXE output would lose its large encoded blob (Bitdefender's `Krypt` heuristics fire on exactly that shape), but the EXE would no longer be single-file and the DB path/fallback logic would change. Needs a measured A/B on the same script.
2. **Code signing** (Azure Trusted Signing is already wired in `release.yml`, secrets pending). Reputation-backed signed builds are the industry-standard fix; expected but unmeasured effect on SmartScreen/Defender.
3. **Replacing PS2EXE** with a different packaging route (e.g. a signed small launcher + plain script) — largest change, only worth measuring if (1)+(2) are insufficient.
4. **False-positive submissions** per build to Microsoft and Bitdefender (forms linked in the README). This clears the *hash*, not the heuristic; it is measured indirectly by the next scan of the same file.

Remember: the goal is to be simpler and more transparent (see the removed `.vbs` launcher, the documented Host/Origin checks, the plain-text source shipped in the repo). Never add obfuscation or AV-evasion; if a mitigation cannot be explained plainly in the README, it does not belong here.
