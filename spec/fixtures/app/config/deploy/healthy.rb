# frozen_string_literal: true

# A stage that meets the hgpacker:doctor checks.
append :linked_dirs, "log"

hgpacker_servers user: "deployer"
