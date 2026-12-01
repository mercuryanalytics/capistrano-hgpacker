# Changelog

## 0.14.0

- Add `hgpacker:doctor`, run after Capistrano's `doctor`: read-only checks that the deploy
  config suits an hg-packer AMI (names, `deploy_to`, deployer user, no
  `capistrano/passenger`, `hgpacker_servers`, discovered roles and `Name` tags, linked
  `log`, hard-coded hosts, a duplicate resque restart). Exits 1 on any FAIL.
- `hgpacker_servers` no longer aborts stage loading on a failed lookup when a doctor task
  was requested, so `hgpacker:doctor` can report it.
