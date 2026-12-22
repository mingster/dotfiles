### Changed

- Retired `node_modules` copies are now removed after 24 hours instead of 7 days, and after 60 minutes while the disk is low. A copy that a process still has open is kept (#2835).
