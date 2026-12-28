# Сертификаты kubelet: CIS 1.2.5, 4.2.9, 4.2.11

Сейчас kubelet отдаёт самоподписанный сертификат, и API-сервер его не проверяет. После настройки kubelet получает сертификат от CA кластера, а API-сервер принимает только такой.

**Порядок важен.** Если включить проверку раньше, чем все ноды получат сертификаты, перестанут работать `kubectl logs`, `exec` и `port-forward`. Сами поды продолжат работать.

Команды запускаются из рабочего каталога кластера, как в `README.md`. Начинать, когда кластер уже работает с Cilium и все ноды Ready.

## 1. Поставить kubelet-serving-cert-approver

Он одобряет запросы kubelet на сертификат, сам Kubernetes этого не делает.

```bash
kubectl apply -f ../v01/kubelet-serving-cert-approver.yaml
kubectl -n kubelet-serving-cert-approver rollout status deploy/kubelet-serving-cert-approver
```

Файл взят без изменений из версии 0.12.1. Образ `ghcr.io/alex1989hu/kubelet-serving-cert-approver:0.12.1` скачивается через зеркало, он должен быть там доступен.

## 2. Включить выпуск сертификатов на всех нодах

В `export_file` поставить значение и собрать конфиги заново:

```bash
kubelet_certs=rotate
```

```bash
bash ../v01/gen-nodes.sh export_file
```

Применить по одной ноде, сначала посмотреть разницу:

```bash
talosctl -n <IP ноды> apply-config --file <нода> --dry-run
talosctl -n <IP ноды> apply-config --file <нода> --mode=no-reboot
```

## 3. Проверить, что сертификат получили все ноды

```bash
kubectl get csr
```

У каждой ноды должен быть запрос `kubernetes.io/kubelet-serving` в состоянии `Approved,Issued`. Одобренные запросы Kubernetes примерно через час удаляет, поэтому надёжнее проверить сам сертификат:

```bash
for ip in $(kubectl get nodes -o jsonpath='{.items[*].status.addresses[?(@.type=="InternalIP")].address}'); do
  echo "$ip $(openssl s_client -connect $ip:10250 </dev/null 2>/dev/null | openssl x509 -noout -issuer)"
done
```

У всех нод издатель должен быть `O = kubernetes`. Если в имени издателя есть `-ca@`, сертификат ещё самоподписанный, и дальше идти нельзя.

Если запрос висит в `Pending`, смотреть журнал approver:

```bash
kubectl -n kubelet-serving-cert-approver logs deploy/kubelet-serving-cert-approver
```

Если `kubectl logs` сам не работает, помогут `kubectl describe csr <имя>` и ручное одобрение `kubectl certificate approve <имя>`.

## 4. Включить проверку на API-сервере

Только после шага 3. В `export_file` заменить значение и собрать конфиги:

```bash
kubelet_certs=verify
```

Меняются только control plane. Применять по одному, как в шаге 2, и после каждого ждать, пока API-сервер перезапустится:

```bash
kubectl -n kube-system get pods -o wide | grep kube-apiserver
```

## 5. Проверить результат

```bash
for n in $(kubectl get nodes -o name); do
  p=$(kubectl -n kube-system get pods --field-selector spec.nodeName=${n#node/},status.phase=Running -o name | head -1)
  kubectl -n kube-system logs $p --tail=1 >/dev/null && echo "$n ok"
done
```

Запрос может попасть на любой API-сервер, поэтому проверять после обновления всех control plane.

## Откат

- Не работают `logs` и `exec` после шага 4: вернуть `kubelet_certs=rotate`, собрать и применить на control plane. `talosctl` от этой проверки не зависит.
- Убрать всё: сначала `rotate`, применить, затем оставить `kubelet_certs=` пустым, применить на всех нодах и удалить approver.

## Что помнить дальше

- Approver нужен постоянно. Без него новые ноды и ноды с истекающим сертификатом не получат новый, и `logs` и `exec` для них сломаются.
- 1.2.5 и 4.2.11 kube-bench засчитает. По 4.2.9 он может оставить предупреждение: проверка ищет флаг `--tls-cert-file`, а здесь сертификат выдаёт кластер. Требование при этом выполнено.
