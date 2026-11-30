head-checks.sh no longer trips ShellCheck SC2155 on its PATH export. The `dirname` result is assigned on its own line before the export. The resulting `PATH` is unchanged.
