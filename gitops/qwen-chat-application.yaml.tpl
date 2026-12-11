# Argo CD Application: deploys charts/qwen-chat from Git and keeps the cluster in sync with it.
# Image repository and tag come from charts/qwen-chat/values.yaml, which the release workflow
# updates after pushing new images to GHCR. infra/deploy.sh fills the __PLACEHOLDERS__ and applies this.
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: qwen-chat
  namespace: argocd
  finalizers:
    - resources-finalizer.argocd.argoproj.io # deleting the app also deletes its resources
spec:
  project: default
  source:
    repoURL: __GIT_REPO_URL__
    targetRevision: __GIT_REVISION__
    path: charts/qwen-chat
    helm:
      valueFiles:
        - values.yaml
      parameters:
        - name: frontend.service.loadBalancerSourceRanges[0]
          value: __ALLOWED_IP__/32
  destination:
    server: https://kubernetes.default.svc
    namespace: qwen-chat
  syncPolicy:
    automated:
      prune: true # remove resources deleted from Git
      selfHeal: true # undo manual changes in the cluster
    syncOptions:
      - CreateNamespace=true
