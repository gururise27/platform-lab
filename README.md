# platform-lab

[![validate](https://github.com/gururise27/platform-lab/actions/workflows/validate.yaml/badge.svg)](https://github.com/gururise27/platform-lab/actions/workflows/validate.yaml)

A local internal developer platform built end to end on a laptop: a Kubernetes cluster provisioned with OpenTofu, applications delivered by ArgoCD (GitOps), CI validation on every pull request, Prometheus and Grafana monitoring, and a self-hosted LLM served from the cluster.

Everything is defined as code in this repo, so the whole platform can be destroyed and rebuilt with a handful of commands.

## Architecture

```mermaid
flowchart LR
    Dev[Developer] -->|git push / PR| GH[GitHub repo]
    GH -->|PR triggers| CI[GitHub Actions<br/>kubeconform + tofu validate]
    CI -->|green check, merge| GH
    GH -->|polled every ~3 min| Argo[ArgoCD]

    subgraph Cluster[kind cluster: platform-lab-tf]
        Argo -->|sync + self-heal| Hello[hello<br/>nginx x3]
        Argo -->|sync + self-heal| Ollama[ollama<br/>llama3.2:1b]
        Prom[Prometheus] --> Graf[Grafana]
        Prom -.scrapes.-> Hello
        Prom -.scrapes.-> Ollama
    end

    Tofu[OpenTofu] -->|creates cluster| Cluster
```

**Flow:** change a manifest on a branch, open a PR, CI validates it, merge to `main`, ArgoCD notices and applies it to the cluster. If someone changes the cluster by hand, ArgoCD reverts it to match Git.

## What is in the repo

| Path | Purpose |
|---|---|
| `infra/` | OpenTofu config that creates the kind cluster (`platform-lab-tf`) |
| `apps/hello/` | Sample nginx app: Deployment (3 replicas, resource limits, readiness probe) and Service |
| `apps/ollama/` | Ollama LLM server: Deployment and Service |
| `argocd/` | ArgoCD `Application` definitions that point at `apps/*` in this repo |
| `monitoring/` | Helm values for `kube-prometheus-stack` (Prometheus and Grafana, trimmed for a laptop) |
| `.github/workflows/` | CI: `kubeconform` schema validation for manifests, `tofu fmt` and `tofu validate` for infra |

## Tech stack

Kubernetes (kind), OpenTofu, ArgoCD, GitHub Actions, Helm, Prometheus, Grafana, Ollama (Llama 3.2 1B).

## Prerequisites

- macOS or Linux with Docker Desktop (allocate at least 8 GB of memory to Docker; 10 GB or more is comfortable)
- `kubectl`, `kind`, `helm`, `opentofu`, `gh`

```bash
brew install kind kubectl helm opentofu gh
```

## Rebuild from scratch

```bash
# 1. Create the cluster
cd infra
tofu init
tofu apply
cd ..
kubectl config use-context kind-platform-lab-tf
kubectl get nodes

# 2. Install ArgoCD
kubectl create namespace argocd
kubectl apply -n argocd --server-side -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml
kubectl get pods -n argocd -w          # wait until all pods are Running

# 3. Tell ArgoCD which apps to run (it then pulls them from this repo)
kubectl apply -f argocd/hello-app.yaml
kubectl apply -f argocd/ollama-app.yaml
kubectl get applications -n argocd     # expect Synced / Healthy

# 4. Install monitoring
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm repo update
helm install monitoring prometheus-community/kube-prometheus-stack \
  -n monitoring --create-namespace \
  -f monitoring/values.yaml

# 5. Pull a model into Ollama (stored in an emptyDir, so repeat after a pod restart)
kubectl exec deploy/ollama -- ollama pull llama3.2:1b
```

## Try it

```bash
# Ask the LLM a question
kubectl port-forward svc/ollama 11434:11434
curl http://localhost:11434/api/generate \
  -d '{"model":"llama3.2:1b","prompt":"Explain Kubernetes in one sentence","stream":false}'

# Open Grafana (lab credentials: admin / admin)
kubectl port-forward svc/monitoring-grafana -n monitoring 3000:80
# then open http://localhost:3000
# Dashboards -> Kubernetes / Compute Resources / Namespace (Pods)

# Open the ArgoCD UI
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath="{.data.password}" | base64 -d; echo
kubectl port-forward svc/argocd-server -n argocd 8081:443
# then open https://localhost:8081 (user: admin)
```

Test GitOps: change `replicas` in `apps/hello/deployment.yaml` on a branch, open a PR, merge it, and watch ArgoCD add or remove pods without a manual `kubectl apply`. Then run `kubectl scale deployment hello --replicas=1` and watch ArgoCD scale it back.

## Lessons learned

Real problems hit while building this, and what each one taught.

**Node `NotReady` after the laptop slept.** The kubelet stopped reporting and the node went `Unknown`. Memory was fine (about 11% used), so the cause was the host sleeping, not resource pressure. Fix: destroy and recreate the cluster from code. This is why the cluster is defined in OpenTofu: a broken cluster is a few minutes to rebuild.

**`ImagePullBackOff` from a bad image tag.** Events showed `not found` for `nginx:does-not-exist`. The rolling update kept the old healthy pods serving traffic, and `kubectl rollout undo` restored the previous version. Debugging order: `get pods`, `describe pod` (read Events), `logs`.

**Failing readiness probe.** The container started but the probe path returned 404, so the pod never became Ready and received no traffic. A running container is not the same as a healthy application. Rolled back with `git revert`, the GitOps way.

**Grafana `OOMKilled` (exit code 137).** Grafana crash-looped under a 256Mi limit while its own logs looked healthy. `describe pod` showed `Last State: OOMKilled`. Fix: raise the memory limit to 768Mi through a PR. Check `Last State`, not just logs.

**CI blocked a bad manifest.** A PR with `replicas: "three"` failed `kubeconform` with `got string, want null or integer`. The change never reached `main`, so ArgoCD never saw it.

**Right-sizing.** Grafana showed the `hello` pods using about 0.2% of their requested CPU. Real usage data is how over-provisioned requests are found and trimmed.

**Secrets hygiene.** The OpenTofu kind provider writes a kubeconfig containing cluster credentials. It is excluded in `.gitignore` along with Terraform state, and `git ls-files` was checked before pushing.

## Design notes

- `main` is protected by a ruleset: changes go through a PR and must pass both CI jobs.
- ArgoCD apps use `automated` sync with `prune` and `selfHeal`, so Git is the source of truth.
- Memory limits are set on workloads; CPU limits are intentionally omitted to avoid throttling.
- Ollama stores models in an `emptyDir`, so models are lost on pod restart. Acceptable for a lab.
- The Grafana password is `admin` for local use only. Never do this on a real cluster.

## Possible next steps

- Persistent volume for Ollama models
- Let ArgoCD manage the `argocd/` folder and the monitoring stack itself (app-of-apps)
- Ingress controller instead of `port-forward`
- Policy enforcement with Kyverno or OPA Gatekeeper
- Right-size resource requests using Prometheus data
- Alerting rules and Alertmanager