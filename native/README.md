# Branchline in Blood

Branchline as a native Mac app, written in [Blood](https://github.com/anomalyco/blood). The Electron app in the parent folder is separate and unchanged; the two keep their data apart.

```sh
export PATH="$HOME/.blood/bin:$PATH"
blood build branchline.main -o /tmp/branchline && /tmp/branchline [REPO]
./bundle.sh        # release/Branchline Native.app, for this Mac only
blood test *.blood # every test
mac/check.sh       # the Objective-C parts, in hidden windows
```

## Releasing a beta

1. `./bundle.sh --sign IDENTITY` makes `release/Branchline-Native-VERSION-arm64.zip`, signed but not yet notarised.
2. Create a draft prerelease named `native-vVERSION-beta.N` with that zip, then push the tag of the same name. Tags starting with `v` release the Electron app, so don't use those.
3. The **Notarise native beta** workflow has Apple check the zip and puts the approved one back on the draft, with its checksum.
4. Publish the draft, still as a prerelease. Neither app offers prereleases as updates.

A later stable version must be higher than the beta's, since the version inside a beta is a plain number.

## Where things are

| Files | What they do |
| --- | --- |
| `main` | The main loop: workers, saving, and the command-line modes below |
| `desk`, `app`, `code`, `tree`, `textbox` | The window, the review screen, drawing code, the file list and the comment box |
| `gittab`, `gitstore`, `gitops` | The Git tab, what it remembers, and every Git action |
| `read`, `snapshot`, `engine` | Comparing branches and building diffs |
| `store` | Projects, reviews and comments, in the Electron app's JSON shape |
| `cloud`, `errands` | Bitbucket screens and the threads behind them |
| `branches`, `remote_files`, `inbox`, `closed`, `publish`, `merge`, `pointers`, `integrations` | Bitbucket reviews: loading, publishing, merging and saved state |
| `ticket`, `tickets`, `jira`, `jira_page` | Jira tickets, and Jira's own page |
| `settings`, `accounts`, `net`, `diagnostics` | Accounts, tokens in the Keychain, requests and their log |
| `shell`, `updates`, `mac/` | Menus, one running copy, updates, and the bridge to macOS |
| `theme`, `kit` | Colours and shared controls |
| `demo` | A pretend Bitbucket and Jira, for films and end-to-end checks |

The window's thread only draws. Reading, saving, Git, Bitbucket and updates each have their own. Everything that changes a Bitbucket review's saved state runs on one thread, in order.

Data is in `~/Library/Application Support/Branchline Native`; `BRANCHLINE_DATA` names another folder.

## Without a window

- `--bench REPO BASE FEATURE` times opening a comparison.
- `--frames REPO BASE FEATURE COUNT SCRIPT` times scrolling. The first 30 or so frames are warm-up.
- `--shot REPO BASE FEATURE OUT.png SCRIPT` and `--film REPO BASE FEATURE DIR SCRIPT` draw pictures.
- `--demo DATA_DIR REPO DIR SCRIPT` films the whole app against the pretend services. It never uses the network.

`action` in `main.blood` lists the script words.

## Things to know about Blood 0.0.19

- `v.on_click` belongs to whatever was declared last. Put it first inside a row, or it lands on the row's last child. `click_tests` checks this.
- Plain text draws no background; wrap it in a row.
- The release compiler refuses some code that `check` and `test` accept, such as an `all` with four fallible branches. Build before committing.
- `if x is .Some(d)` copies. To change what is inside, take it out and put it back.
- Two commands on one database cancel each other; give each its own with `--db`.
