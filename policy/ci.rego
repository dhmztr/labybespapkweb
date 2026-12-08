package main

import rego.v1

has_need(needs, target) if {
  needs == target
}

has_need(needs, target) if {
  is_array(needs)
  target in needs
}

# 1. Zasada najmniejszych uprawnień (permissions: contents: read)
deny contains msg if {
  not input.permissions
  msg := "Workflow musi jawnie definiować sekcję 'permissions'."
}

deny contains msg if {
  input.permissions.contents != "read"
  msg := "Uprawnienie 'permissions.contents' musi być ograniczone do 'read'."
}

# 2. Wymagane etapy bezpieczeństwa (SAST, DAST, Cosign)
deny contains msg if {
  not input.jobs["sast-and-policy"]
  msg := "Pipeline musi zawierać job skanowania SAST ('sast-and-policy')."
}

deny contains msg if {
  not input.jobs["build-and-dast"]
  msg := "Pipeline musi zawierać job skanowania DAST ('build-and-dast')."
}

deny contains msg if {
  not input.jobs["push-and-sign"]
  msg := "Pipeline musi zawierać job podpisywania artefaktów Cosign ('push-and-sign')."
}

# 3. Wymuszona kolejność: DAST po SAST, deploy po podpisaniu Cosign
deny contains msg if {
  job := input.jobs["build-and-dast"]
  not has_need(job.needs, "sast-and-policy")
  msg := "Job 'build-and-dast' musi zależeć od 'sast-and-policy' (needs)."
}

deny contains msg if {
  job := input.jobs["deploy-and-verify"]
  not has_need(job.needs, "push-and-sign")
  msg := "Job 'deploy-and-verify' musi zależeć od 'push-and-sign' (needs)."
}

# 4. Ochrona przed nieautoryzowanym uruchomieniem (każdy job ma warunek 'if')
deny contains msg if {
  some job_name, job in input.jobs
  not job["if"]
  msg := sprintf("Job '%s' musi posiadać warunek 'if' ograniczający uruchomienie.", [job_name])
}

# 5. Brak jawnych sekretów w globalnej sekcji env
deny contains msg if {
  some env_key, _ in input.env
  lower_key := lower(env_key)
  some forbidden in ["secret", "password", "token", "private_key"]
  contains(lower_key, forbidden)
  msg := sprintf("Zmienna środowiskowa '%s' wygląda na sekret — użyj GitHub Secrets.", [env_key])
}
