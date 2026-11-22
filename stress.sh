hey -n 10000 -c 100 https://demo.homelab.local/
hey -n 5000  -c 50  https://argocd.homelab.local/auth/login

kubectl create ns stress
for i in $(seq 1 6); do
  kubectl -n stress run cpu-$i --image=alexeiled/stress-ng --restart=Never \
    --limits=cpu=1,memory=256Mi -- --cpu 1 --vm 1 --vm-bytes 200M --timeout 3m
done
kubectl -n stress get pods -w
