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

# 6. Zakaz trywialnych warunków 'if' na jobach (if: true, always(), success(), !false)
trivial_conditions := {"true", "always()", "success()", "!false"}

normalize_condition(c) := n if {
  is_string(c)
  s1 := lower(trim_space(c))
  s2 := trim_suffix(trim_prefix(s1, "${{"), "}}")
  n := replace(replace(replace(s2, " ", ""), "\t", ""), "\n", "")
}

trivial_if(c) if {
  is_boolean(c)
  c == true
}

trivial_if(c) if {
  normalize_condition(c) in trivial_conditions
}

deny contains msg if {
  some job_name, job in input.jobs
  trivial_if(job["if"])
  msg := sprintf("Job '%s' ma trywialny warunek 'if' (%v) — nie ogranicza uruchomienia.", [job_name, job["if"]])
}

# 7. Uprawnienia: brak write-all i zapisu poza id-token
deny contains msg if {
  is_string(input.permissions)
  input.permissions != "read-all"
  msg := sprintf("Globalne 'permissions: %s' jest niedozwolone — użyj 'contents: read' lub 'read-all'.", [input.permissions])
}

deny contains msg if {
  some job_name, job in input.jobs
  job.permissions == "write-all"
  msg := sprintf("Job '%s' nie może mieć 'permissions: write-all'.", [job_name])
}

deny contains msg if {
  some job_name, job in input.jobs
  is_object(job.permissions)
  some scope, level in job.permissions
  level == "write"
  scope != "id-token"
  msg := sprintf("Job '%s' ma uprawnienie zapisu '%s: write' — dozwolone jest tylko 'id-token: write'.", [job_name, scope])
}

# 8. Release (push + deploy) wyłącznie z gałęzi main
release_jobs := {"push-and-sign", "deploy-and-verify"}

deny contains msg if {
  some job_name in release_jobs
  job := input.jobs[job_name]
  not contains(sprintf("%v", [job["if"]]), "github.ref == 'refs/heads/main'")
  msg := sprintf("Job '%s' musi mieć warunek \"github.ref == 'refs/heads/main'\".", [job_name])
}

deny contains msg if {
  some job_name in release_jobs
  job := input.jobs[job_name]
  some ref in regex.find_n(`refs/heads/[A-Za-z0-9._/-]+`, sprintf("%v", [job["if"]]), -1)
  ref != "refs/heads/main"
  msg := sprintf("Job '%s' dopuszcza release z gałęzi innej niż main ('%s').", [job_name, ref])
}

# 9. Deploy tylko przez środowisko 'production' (wymagani recenzenci)
environment_name(env) := env if is_string(env)

environment_name(env) := env.name if is_object(env)

deny contains msg if {
  job := input.jobs["deploy-and-verify"]
  not environment_name(job.environment) == "production"
  msg := "Job 'deploy-and-verify' musi używać 'environment: production'."
}

# 10. Serializacja release (concurrency)
concurrency_group(c) := c if is_string(c)

concurrency_group(c) := c.group if is_object(c)

deny contains msg if {
  some job_name in release_jobs
  job := input.jobs[job_name]
  not concurrency_group(job.concurrency)
  msg := sprintf("Job '%s' musi definiować 'concurrency' (grupa release).", [job_name])
}

# 11. Weryfikacja podpisu Cosign przed wdrożeniem
deny contains msg if {
  job := input.jobs["deploy-and-verify"]
  not has_cosign_verify(job)
  msg := "Job 'deploy-and-verify' musi zawierać krok z 'cosign verify' przed wdrożeniem."
}

has_cosign_verify(job) if {
  some step in job.steps
  contains(step.run, "cosign verify")
}
