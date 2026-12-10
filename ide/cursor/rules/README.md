# Global Cursor rules

`~/.cursor/rules` links here (`script/setup-cursor.sh`). A real `~/.cursor/rules` folder is first moved to `~/.cursor/rules.bak-<timestamp>`, so copy any rule you want to keep back from there. These rules apply in every repo, so they stay generic and few:

| Rule | Applies |
| --- | --- |
| `github.mdc` | always: git and GitHub habits |
| `cursor-rules.mdc` | when editing `.cursor/rules/**` |
| `android-ui-standards.mdc` | when editing `**/*.kt` or `**/res/**/*.xml` |
| `ios-ui-standards.mdc` | when editing `**/*.swift` |

Project conventions belong in each repo's own `AGENTS.md` and `.cursor/rules/`, not here.
