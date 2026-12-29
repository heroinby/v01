# Подготовка кластера Talos, v0.1

Для Talos 1.14 и новее, Cilium без kube-proxy, CIS Kubernetes Benchmark 2.0 включён по умолчанию.

Конфиги проверены через `talosctl validate` на 1.14.0, 1.14.9 и 1.15.0. На живых нодах комплект ещё не проверялся.

## Что в каталоге

| Файл | Назначение |
|---|---|
| `export_file.example` | Переменные кластера |
| `gen-nodes.sh` | Собирает конфиг каждой ноды |
| `patch.yml` | Общие настройки всех нод |
| `patch-controlplane.yml` | Audit policy и OIDC Keycloak, только control plane |
| `net-static.yml`, `net-bond.yml` | Ручной адрес или bond |
| `install-san.yml` | Диск с СХД и образ с extension |
| `patch-cis.yml`, `patch-cis-controlplane.yml` | Правки CIS |
| `cilium-values.yaml` | Параметры Cilium |
| `patch-kubelet-certs*.yml`, `kubelet-serving-cert-approver.yaml` | Сертификаты kubelet, шаг 9 |
| `kubelet-certs.md` | Инструкция к шагу 9 |
| `cis-2.0.md` | Что закрыто по CIS, исключения |

Все адреса, имена, домены и WWN в примерах вымышленные.

`kubelet-serving-cert-approver.yaml` взят без изменений из [alex1989hu/kubelet-serving-cert-approver](https://github.com/alex1989hu/kubelet-serving-cert-approver) 0.12.1, лицензия Apache 2.0 лежит рядом.

**Не отправляйте в git файлы с настоящими значениями.** `.gitignore` не пропустит секреты и конфиги нод, но не заметит, если вписать свои адреса и сертификаты в сами патчи. Для работы сделайте отдельную закрытую копию.

## 1. Подготовить окружение

- Нужны `talosctl`, `kubectl`, `helm`, `dig` и `ansible-vault`. Версия `talosctl` должна совпадать с версией Talos на нодах.
- Реестр-зеркало должно отдавать образы из `docker.io`, `registry.k8s.io`, `ghcr.io`, `quay.io`, `gcr.io` и `factory.talos.dev`.
- Выделить VIP для kube-api и имя в DNS для него, отдельный VIP для балансировки.
- Имена всех нод должны определяться через DNS. Если имени нет, адрес задаётся в `<нода>.env`.
- Загрузить ноды с образа Talos, чтобы они ждали конфиг.

## 2. Заполнить патчи (один раз)

В файлах стоят заглушки. Найти их:

```bash
grep -n 'REDACTED\|example.com\|198.51.100.10\|198.51.100.20' v01/*.yml
```

- `patch.yml`: корневой сертификат, адрес реестра, домен, сервер времени `198.51.100.10`, syslog `198.51.100.20`.
- `patch-controlplane.yml`: сертификат CA, адрес, realm и audience Keycloak.
- `net-bond.yml`: имя реестра, при необходимости имена карт и режим bond.
- `install-san.yml`: адрес syslog.

В сертификате нужно сохранить отступ, как у заглушки.

## 3. Создать каталог кластера и секреты

Каталог кластера создаётся рядом с репозиторием `v01`, не внутри него, все следующие команды запускаются из него:

```bash
mkdir k8s && cd k8s
cp ../v01/export_file.example export_file
```

Заполнить `export_file`. Для нод с отличиями создать файлы `<нода>.env`, например `k8s-w3.env`:

```bash
net=net-bond
disk_id=wwn-0x60000000000000000000000000000001
install_image=docker.artifacts.example.com/metal-installer/SCHEMATIC_ID:v1.14.9
```

`SCHEMATIC_ID` заменить на id своего образа из Image Factory. Имя диска можно посмотреть на ноде, которая ждёт конфиг: `talosctl get disks --insecure -n <IP> -o yaml`, поле `symlinks`.

Версия Kubernetes: в примере стоит 1.37.1. Cilium 1.20 официально проверен на 1.33-1.36, поэтому 1.36 безопаснее.

```bash
source ./export_file
talosctl gen secrets -o secrets.yaml
talosctl gen config --with-secrets secrets.yaml --kubernetes-version $version_k8s --dns-domain $cluster_name.$domain $cluster_name.$domain https://$vip_kube_api:6443
```

`--dns-domain` задаёт домен кластера вместо `cluster.local`, здесь он совпадает с именем кластера, например `k8s.example.com`. Менять его на работающем кластере нельзя без пересоздания: на него завязаны адреса сервисов.

Всю зону с этим именем внутри кластера обслуживает CoreDNS. Если в корпоративном DNS в ней есть свои записи, например `ingress.k8s.example.com`, поды их не увидят.

`secrets.yaml` создаётся один раз. Если создать его заново, конфиги не подойдут к работающему кластеру.

## 4. Собрать конфиги нод

```bash
bash ../v01/gen-nodes.sh export_file
```

Для каждой ноды появится файл с её именем. В строке «готов» проверить роль, IP, сеть и диск. Сообщение о заглушке вместо сертификата значит, что шаг 2 не закончен. Предупреждение про `.machine.files` можно пропустить.

## 5. Запустить первый control plane

Если нода сейчас получила по DHCP другой адрес, вместо имени в `-n` указать его.

```bash
talosctl apply-config --insecure -n $first_master --file $first_master
```

Нода установит Talos и перезагрузится. Когда она начнёт отвечать, выполнить bootstrap, один раз на весь кластер:

```bash
export TALOSCONFIG=$PWD/talosconfig
talosctl config endpoint $first_master $masters_hosts
talosctl -n $first_master -e $first_master version
talosctl -n $first_master -e $first_master bootstrap
talosctl -n $first_master -e $first_master kubeconfig ./kubeconfig
export KUBECONFIG=$PWD/kubeconfig
```

## 6. Поставить Cilium

Делать сразу после bootstrap: без сети ноды не станут Ready.

```bash
source ./export_file
helm repo add cilium https://helm.cilium.io/
helm install cilium cilium/cilium --version 1.20.6 --namespace kube-system --set hubble.peerService.clusterDomain=$cluster_name.$domain -f ../v01/cilium-values.yaml
```

## 7. Добавить остальные ноды

```bash
for h in $masters_hosts $worker_hosts; do talosctl apply-config --insecure -n $h --file $h; done
kubectl get nodes -o wide
```

Дождаться, пока все ноды станут Ready.

## 8. Проверить токены приложений (CIS 1.2.30)

Правки CIS включены сразу, поэтому токен сервисного аккаунта живёт около часа. Приложение, которое прочитало его один раз при старте, потом получает 401. Счётчик `serviceaccount_stale_tokens_total` здесь не поможет: он считает только продлённые токены.

Развернуть приложения, подождать больше часа и посмотреть ошибки на каждом control plane:

```bash
for h in $first_master $masters_hosts; do
  talosctl -n $h read /var/log/audit/kube/kube-apiserver.log | grep '"code":401' | grep -o '"sourceIPs":\[[^]]*\],"userAgent":"[^"]*"' | sort | uniq -c
done
```

По IP найти под: `kubectl get pods -A -o wide | grep <IP>`. Если там адрес ноды, ориентироваться на `userAgent`. В журнале могут быть и посторонние 401, например от сканеров.

Подтвердить причину можно в журнале API-сервера, там будет `service account token has expired`:

```bash
kubectl -n kube-system logs kube-apiserver-<control plane> | grep 'token has expired'
```

Если нужно узнать имя сервисного аккаунта:

1. В `patch-cis-controlplane.yml` временно поставить `service-account-extend-token-expiration: "true"`, собрать конфиги и применить на control plane (раздел «Изменить настройки позже»).
2. Перезапустить приложения и подождать больше часа. Они продолжат работать, а в audit-журнале появится пометка `authentication.k8s.io/stale-token` с именем аккаунта.
3. Обновить или исправить приложения, вернуть `"false"` и применить снова.

## 9. Включить сертификаты kubelet (CIS 1.2.5, 4.2.9, 4.2.11)

Это отдельный шаг, по умолчанию он выключен: без approver в кластере перестанут работать `kubectl logs` и `exec`. Порядок в `kubelet-certs.md`.

## 10. Проверить CIS

Запустить kube-bench с профилем `cis-2.0` по [документации Talos](https://docs.siderolabs.com/talos/v1.14/security/talos-default-hardening-and-cis-compliance). Ожидаемые исключения перечислены в `cis-2.0.md`.

## 11. Спрятать секреты

В каталоге кластера лежат ключи всего кластера: `secrets.yaml`, `controlplane.yaml`, `worker.yaml`, `talosconfig`, `kubeconfig` и файлы нод. В git их можно класть только зашифрованными:

```bash
ansible-vault encrypt secrets.yaml controlplane.yaml worker.yaml talosconfig kubeconfig $first_master $masters_hosts $worker_hosts
```

Пароль сохранить в KeePass. Для следующих изменений файлы нужно расшифровать через `ansible-vault decrypt`.

## Изменить настройки позже

Поправить `export_file`, `<нода>.env` или патч, собрать конфиги заново (шаг 4) и применить по одной ноде:

```bash
talosctl -n <нода> apply-config --file <нода> --dry-run
talosctl -n <нода> apply-config --file <нода> --mode=no-reboot
```

Если изменение требует перезагрузки, команда откажется его применять. Тогда запустить её без `--mode`.

Выключить правки CIS: `cis=no` в `export_file`.
