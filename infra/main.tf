terraform {
  required_providers {
    kind = {
      source  = "tehcyx/kind"
      version = "~> 0.9"
    }
  }
}

resource "kind_cluster" "lab" {
  name           = "platform-lab-tf"
  wait_for_ready = true
}