# WebI Change Source — PowerShell Quick Start

Bulk-change the universe/data source of Web Intelligence documents via the BI REST API.

> **Note:** These scripts are a **starting point** — a practical, working base to build from. They cover the core Change Source workflow but are not an exhaustive implementation of the underlying BI REST APIs. Feel free to extend them to match your environment's specific needs (additional error handling, bulk scheduling, logging, etc.).

---

## Prerequisites

- Access to the SAP BusinessObjects server (Tomcat URL + CMS address)
- A BI user with rights to open the documents **and** use the target universe
- The **SI_ID** of the target data source (see [How to find SI_IDs and CUIDs](#how-to-find-si_ids-and-cuids))
- The **SI_IDs** of the WebI documents to migrate
- *(Optional)* The **SI_ID or CUID** of the source data source, if you want to filter which data providers are remapped
- Windows PowerShell 5.1 (built-in on Windows 10/11) — no extra install needed

---

## 1 · Clone the repository and prepare the config

```powershell
git clone https://github.com/SAP-samples/businessobjects-suite-howto-and-samples
cd businessobjects-suite-howto-and-samples\web-intelligence\tools\Automation\ChangeSource

# Create your local config from the template (git-ignored).
# The destination folder does not exist in the repo — create it first.
New-Item -ItemType Directory -Force -Path .\Powershell\environments | Out-Null
Copy-Item .\bruno\environments\my-env.bru.template .\Powershell\environments\my-env.bru
```

Open `Powershell\environments\my-env.bru` in any text editor and fill in your values:

```text
vars {
  baseUrl: http://myserver:8080        # Tomcat root — do NOT include /biprws
  cms: myserver:6400
  user: alice
  password: mysecretpassword
  auth: secEnterprise                  # secEnterprise | secLDAP | secWinAD | secSAPR3
  targetuniverse: 5406                 # SI_ID of the target data source (must be numeric — see below)
  sourceuniverse:                      # optional filter — SI_ID (e.g. 1234) or CUID (e.g. AZPxBfKNAldNiU6evXxJB7E); leave blank to remap ALL data providers (see "Filtering by source universe" below)
  runnerAction: test                   # start with "test" — change to "change" only after review
  strategyMode: default
  docIds: 5418,5403,62362              # comma-separated WebI document SI_IDs
  logonToken:           # leave blank — filled at runtime by the script
  mappingPayload:        # leave blank — filled at runtime by the script
  mappingStrategies:     # leave blank to use the safe default (see Mapping strategies section)
}
```

> **Where does each launcher look?** The `.bat` files resolve `environments\my-env.bru` relative to their own folder:
> - `Powershell\Run-ChangeSource-PowerShell.bat` → reads `Powershell\environments\my-env.bru`
> - `java\Run-ChangeSource-JavaNoJar.bat` → reads `java\environments\my-env.bru`
>
> The template at `bruno\environments\my-env.bru.template` is the source to copy from. Create one copy per runner you use.
```

### How to find SI_IDs and CUIDs

You can retrieve SI_IDs and CUIDs using any of the following methods.

#### Option 1 — Query Builder *(recommended, no REST API knowledge needed)*

The Query Builder is a built-in CMC tool accessible directly in your browser:

```
http://myserver:8080/AdminTools/
```

> Replace `myserver:8080` with your Tomcat host and port. Log in with a CMS admin account.

**Universe SI_ID and CUID:**

```sql
SELECT SI_ID, SI_CUID, SI_NAME, SI_KIND FROM CI_APPOBJECTS
WHERE SI_KIND IN ('DSL.MetaDataFile', 'Universe')
AND SI_NAME LIKE '%eFashion%'
```

Replace `eFashion` with part of the universe name. The result shows both SI_ID (numeric) and SI_CUID for each match. Use `SI_ID` for `targetuniverse` and either `SI_ID` or `SI_CUID` for `sourceuniverse`.

**WebI document SI_IDs:**

```sql
SELECT SI_ID, SI_PATH FROM CI_INFOOBJECTS
WHERE SI_KIND = 'Webi'
AND SI_NAME = 'ZZ_Sales'
```

Replace `ZZ_Sales` with the exact document name. `SI_PATH` helps confirm you have the right document when multiple reports share the same name.

> **Tip:** omit the `AND SI_NAME = …` clause to list all universes or all WebI documents.

#### Option 2 — CMC (Central Management Console)

**Universe SI_ID and CUID:** go to **Universes**, right-click the universe → **Properties → General**. The SI_ID and CUID are listed there.

**WebI document SI_ID:** go to **Web Intelligence Documents**, right-click the document → **Properties → General**. The SI_ID is listed there.

#### Option 3 — BI Launchpad

Open the document → **Properties → General → SI_ID**.

#### Option 4 — BI REST API (`biprws`)

The REST API requires a logon token first. Step 1 — authenticate:

```
POST http://myserver:8080/biprws/logon/long
Content-Type: application/json
Accept: application/json

{
  "userName": "alice",
  "password": "mysecretpassword",
  "auth": "secEnterprise"
}
```

The response contains a `logonToken` value. Pass it as the `X-SAP-LogonToken` header in all subsequent calls.

Step 2 — **Universe SI_ID:**

```
GET http://myserver:8080/biprws/infostore?query=SELECT%20SI_ID,SI_NAME%20FROM%20CI_APPOBJECTS%20WHERE%20SI_KIND='DSL.MetaDataFile'%20AND%20SI_NAME='eFashion.unx'
X-SAP-LogonToken: <logonToken>
Accept: application/json
```

Step 2 — **WebI document SI_IDs:**

```
GET http://myserver:8080/biprws/raylight/v1/documents
X-SAP-LogonToken: <logonToken>
Accept: application/json
```

Returns a JSON list with `id` (= SI_ID), `name`, and `folderId` for each document.

Step 3 — log off when done:

```
POST http://myserver:8080/biprws/logoff
X-SAP-LogonToken: <logonToken>
```

---

## 2 · Dry run first

```powershell
cd .\Powershell
.\Run-ChangeSource-PowerShell.bat -Test
```

> The `.bat` automatically resolves the path to `environments\my-env.bru` relative to its own folder — you don't need to `cd` back to the repo root.

The script logs in, opens each document, computes the source mapping, prints the result, and logs off — **it does not save any changes**.  
Documents with multiple queries (data providers) are fully supported — each query is processed individually and reported separately.

Review the output. For each data provider you will see three phases:

```
    DP "Sales" (DP0)
    |
      1. Identify this DP uses AZPxBfKNAldNiU6evXxJB7E -> MATCH (will be changed)
      2. Mapping  computing (default) ...
         Mapping  42 object(s): 40 Ok, 2 not-Ok
            [Ok]
            Ok  OBJ_100 ('Country') -> OBJ_100 ('Country')
            Ok  OBJ_101 ('국가명')  -> OBJ_101 ('국가명')
            ...
            [Not-Ok]
            Unmatched  OBJ_146 ('Revenue') -x (no match)  (No matching object found in target)
            Unmatched  OBJ_201 ('매출액')  -x (no match)
      3. Change   DRY RUN: AZPxBfKNAldNiU6evXxJB7E -> 19912 (not applied)
```

- **Phase 1 — Identify**: resolves the DP's current universe CUID and compares it against the source filter (if set). The `->` arrow shows the verdict: `MATCH (will be changed)` or `SKIP` with the mismatching CUIDs.
- **Phase 2 — Mapping**: computes the object mapping between source and target universes. Each line shows `source -> target` for matched objects, or `source -x (no match)` for unmatched ones.
- **Phase 3 — Change**: in dry-run mode, shows what _would_ happen. In change mode, applies the mapping and reports `OK` or `FAILED` with the server error.

By default the script also prints the full HTTP request/response trace for each REST call (useful for debugging). To suppress it and show only the workflow steps, add `-NoHttpTrace`:

```powershell
.\Run-ChangeSource-PowerShell.bat -Test -NoHttpTrace
```

To suppress the `[Ok]` mapping detail block and show only failures, add `-NoVerbose`:

```powershell
.\Run-ChangeSource-PowerShell.bat -Test -NoVerbose
```

Both can be combined for the cleanest output:

```powershell
.\Run-ChangeSource-PowerShell.bat -Test -NoHttpTrace -NoVerbose
```

When `not-Ok` objects appear, check:
- The `targetuniverse` SI_ID points to the right universe
- The matching strategy (`strategyMode: custom`) covers renamed or reorganised objects
- The `Removal` strategy is set to `false` (default) if you want to keep unmatched report objects rather than delete them

You can override `docIds` for a single run without editing the config:

```powershell
.\Run-ChangeSource-PowerShell.bat -DocIds "5418,5403" -Test
```

You can also pin the source universe on the command line:

```powershell
# Only remap data providers that currently use universe 1234 → universe 5406
.\Run-ChangeSource-PowerShell.bat -SourceUniverse 1234 -TargetUniverse 5406 -Test
```

---

## 3 · Apply the change

Once the dry run looks correct, run in change mode:

```powershell
.\Run-ChangeSource-PowerShell.bat
```

This applies and saves the new source mapping for every document in `docIds`.

> **Save is automatic and immediate.** As soon as a data provider is successfully changed, the document is saved with no further confirmation. If no data provider was changed (e.g. all mappings failed), the document is not saved. Always keep a backup before running in change mode.

---

## Filtering by source universe

By default the script remaps **all** data providers in each document to the
target universe. This is sufficient when every data provider should be changed.

When a document has data providers pointing to **different universes** and you
only want to remap the ones linked to a specific source, set `sourceuniverse`
to the SI_ID or CUID of that source universe.

```text
sourceuniverse: 1234                   # only remap DPs currently using universe 1234
sourceuniverse: AZPxBfKNAldNiU6evXxJB7E   # same, using the CUID instead
targetuniverse: 5406                   # … and change them to universe 5406
```

Or pass it on the command line without touching the config:

```powershell
.\Run-ChangeSource-PowerShell.bat -SourceUniverse 1234 -TargetUniverse 5406
```

Leave `sourceuniverse` blank (the default) to remap **all** data providers in the document to the target universe, regardless of their current source.

### How source identification works

The Raylight API does not always return a numeric `dataSourceId` in the data
provider list. To identify each provider's current universe reliably, the
runners read the individual data-provider detail endpoint and extract the
`dataSourceCuid` field, which is always present. This CUID is then compared
against the configured `sourceuniverse` filter (if any).

When `sourceuniverse` is a numeric SI_ID, the runners resolve it to a CUID
once via a CMS query, then compare CUIDs for every data provider. When it is
already a CUID, no CMS query is needed.

The BI user therefore needs:
- **Read access** to each data provider's universe (so the detail endpoint returns `dataSourceCuid`)
- **CMS query rights** if `sourceuniverse` is given as a numeric SI_ID (to resolve SI_ID → CUID)

Successful CUID lookups are cached per run. The `[SOURCE]` output line shows
the resolved source CUID and the configured target SI_ID for each data
provider. An unresolved source is reported as `SOURCE_RESOLUTION_FAILED`.

The Java runner also accepts `--sourceuniverse` and `--targetuniverse` overrides:

```text
Run-ChangeSource-JavaNoJar.bat --sourceuniverse 19908 --targetuniverse 19912 --docIds 20043,20041 --test
```

---

## Mapping strategies

The `strategyMode` config value controls how report objects in the source data provider are matched to objects in the target data source.

| `strategyMode` | Behaviour |
|---|---|
| `default` | Server's built-in matching — plain GET, no strategies body sent |
| `custom` | You control the matching rules via the `mappingStrategies` JSON variable |

When `strategyMode: custom` and `mappingStrategies` is blank, the following safe default is used automatically:

```json
{
  "strategies": {
    "strategy": [
      { "name": "SamePath",          "enabled": true  },
      { "name": "SameTechnicalName", "enabled": true  },
      { "name": "SameName",          "enabled": true  },
      { "name": "Removal",           "enabled": false }
    ]
  }
}
```

| Strategy | What it does |
|---|---|
| `SamePath` | Match objects by folder path in the universe |
| `SameTechnicalName` | Match by technical name |
| `SameName` | Match by display name |
| `Removal` | **`false` (recommended)** — unmatched objects are kept in the report. Set to `true` to remove unmatched report objects. |

To override, paste your JSON directly into the `mappingStrategies` line in `my-env.bru`:

```text
mappingStrategies: {"strategies":{"strategy":[{"name":"SamePath","enabled":true},{"name":"Removal","enabled":false}]}}
```

Or pass `-StrategyMode custom` on the command line — the script will use the value from `mappingStrategies` in the config, or fall back to the safe default if it is blank.

> **Note:** strategies are sent on the mapping **compute** request (GET). Sending strategies on the apply request (POST) is rejected by the server with `400 WSR 00103`.

---

## Annex A — Bruno (interactive exploration)

[Bruno](https://www.usebruno.com/) lets you run the requests interactively and inspect each HTTP call.

1. Open the `bruno/` folder as a collection in Bruno.
2. Select the **my-env** environment.
3. Run **`00 - Bulk Change Source (All-in-One)`** — this is equivalent to running the PowerShell script.

Individual step-by-step requests (`01 - Logon.bru` … `07 - Logoff.bru`) are useful for debugging.

**`08 - Lookup Universe (CMS Query)`** is a standalone helper: after logging in (`01`), run it to search universes by name and get both SI_ID and CUID for each match. Use the results to fill in `targetuniverse` and `sourceuniverse` in your environment config.

---

## Annex B — Java (no JAR)

A JDK (not just a JRE) must be installed and `javac` available on PATH.

```bat
cd ChangeSource\java
Run-ChangeSource-JavaNoJar.bat --test
Run-ChangeSource-JavaNoJar.bat                   # apply
Run-ChangeSource-JavaNoJar.bat --docIds 5418,5403 --test   # override docIds
```

The launcher compiles `java\ChangeSource.java` on first run; compiled classes go into an `out\` folder.

---

## Annex C — What happens internally

1. POST `/biprws/logon/long` → obtain `X-SAP-LogonToken`
2. *(If `sourceuniverse` is a numeric SI_ID)* POST `/biprws/v1/cmsquery` → resolve SI_ID to CUID (cached)
3. GET `/biprws/raylight/v1/documents/{docId}` for each document
4. GET `/biprws/raylight/v1/documents/{docId}/dataproviders` — list data providers
5. For each data provider: GET `.../dataproviders/{dpId}` → extract `dataSourceCuid`
6. Compare `dataSourceCuid` against `sourceuniverse` filter (skip non-matching DPs)
7. GET `.../dataproviders/mappings?originDataproviderIds={dpId}&targetDatasourceId={targetId}&skipChecking=false` — compute mapping
8. POST the computed mapping payload to the same `.../dataproviders/mappings?...` URL — apply change source
9. PUT empty body to save the document
10. PUT `occurrences/0` to `Unused` to close the document session
11. POST `/biprws/logoff`

---

## Troubleshooting

| Symptom | Fix |
|---------|-----|
| `Env file not found` | Confirm `Powershell\environments\my-env.bru` exists (copy from `bruno\environments\my-env.bru.template`). Each launcher reads the env file from its own folder. |
| Logon failed (401) | Check `baseUrl` (no `/biprws`), `cms`, `user`, `password`, `auth` |
| Document not found (404) | Verify the SI_ID in `docIds` |
| Not authorized (403) | The user must be able to open the document and use the target universe |
| Wrong universe mapped | Stop. Verify `targetuniverse` SI_ID in the CMC before running in change mode |
| Mixed-universe document remapped incorrectly | Set `sourceuniverse` to the SI_ID or CUID of the specific source you want to remap — see "Filtering by source universe" |
| `[SKIP]` all data providers | The `sourceuniverse` filter does not match any DP's current universe. Verify the value in the CMC or use the `08 - Lookup Universe` Bruno request |
| `SOURCE_RESOLUTION_FAILED` | The runner could not read the data provider details or execute the CMS query. Check that the BI user has read access to the universe and CMS query rights |
| `not-Ok` objects in mapping detail | The source object could not be matched in the target universe. Check the `targetuniverse` SI_ID and consider `strategyMode: custom` |
| Non-ASCII names show `?` or garbled characters | The console code page may not be UTF-8. The script sets UTF-8 automatically; if the issue persists run `chcp 65001` manually before launching |
| `javac` not found | Install a JDK (not just a JRE); add `%JAVA_HOME%\bin` to PATH |
