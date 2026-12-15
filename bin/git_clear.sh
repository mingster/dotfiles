#!/bin/bash
#
#git gc --prune=now
# The daily wrap-up sets GIT_CLEAR_PRUNE to a grace period, so objects a worker is still writing survive (#2625).
git gc --prune="${GIT_CLEAR_PRUNE:-now}" --aggressive
git remote prune origin
