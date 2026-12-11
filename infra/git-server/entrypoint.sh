#!/bin/sh
set -eu

REPO_DIR="/var/lib/git/devsecops-pipeline.git"

if [ ! -d "$REPO_DIR" ]; then
    git init --bare --initial-branch=main "$REPO_DIR"
fi

git --git-dir="$REPO_DIR" config http.receivepack true
git --git-dir="$REPO_DIR" config receive.denyCurrentBranch ignore
chown -R apache:apache /var/lib/git

exec httpd -DFOREGROUND
