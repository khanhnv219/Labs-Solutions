# Implement Cloud Security Fundamentals on Google Cloud: Challenge Lab || [GSP342](https://www.skills.google/course_templates/645/labs/593323) ||

> Cập nhật theo lab guide hiện hành (Manual Last Updated **November 9, 2026**).
> **Lưu ý quan trọng so với bản cũ:** custom role và service account đã được
> **tạo sẵn khi Start Lab** — KHÔNG chạy `gcloud iam roles create` hay
> `gcloud iam service-accounts create` nữa. Task 1/2 chỉ review/verify.

## Tóm tắt các task

| Task | Nội dung |
|---|---|
| 1 | Review custom security role có sẵn (5 quyền `storage.*`) |
| 2 | Verify service account có sẵn cho cluster |
| 3 | Bind `roles/monitoring.viewer`, `roles/monitoring.metricWriter`, `roles/logging.logWriter` + custom role vào SA (kèm `--condition=None`) |
| 4 | Tạo GKE Standard **private cluster** zonal, 1 node, disk `pd-standard` 50GB, mạng `orca-build-vpc` / subnet `orca-build-subnet`, master authorized networks = IP nội bộ của `orca-jumphost` /32, `--enable-ip-alias --enable-private-nodes --enable-private-endpoint`, master CIDR `/28` |
| 5 | SSH vào `orca-jumphost`, cài `kubectl` + `google-cloud-cli-gke-gcloud-auth-plugin`, `get-credentials --internal-ip`, deploy `hello-server` (`gcr.io/google-samples/hello-app:1.0`) |

## Chạy script (Cloud Shell)

Script tự dò Project ID, zone (từ `orca-jumphost`), custom role và service
account có sẵn; chỉ hỏi nhập thêm **tên cluster** (lấy ở panel bên trái của
lab). Các giá trị dò được thì nhấn Enter để chấp nhận.

```bash
curl -LO "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Implement%20Cloud%20Security%20Fundamentals%20on%20Google%20Cloud%20Challenge%20Lab/gsp342.sh"
grep "fix1-2026-12-12" gsp342.sh   # kiểm tra đúng bản mới nhất
chmod +x gsp342.sh
./gsp342.sh
```

Script chạy thẳng từ Task 1 đến Task 5, **không dừng giữa chừng** (xem mục
Pause points). Tạo cluster mất vài phút, script tự poll trạng thái `RUNNING`.
Chạy lại script khi lỗi là an toàn (idempotent): binding IAM lặp lại không
sao, cluster/deployment đã có thì bỏ qua bước tạo.

## Pause points (điểm dừng) — không có, có chủ đích

- Không task nào xóa hay thay đổi resource khiến task trước không check
  được nữa: role, SA, bindings, cluster và deployment đều tồn tại đến cuối
  lab, nên không cần Check trước khi xóa/sửa.
- Task 5 phụ thuộc cluster `RUNNING`, nhưng script tự poll chờ thay vì bắt
  người dùng dừng tay.
- Không có bước Console bắt buộc: mọi thứ làm được bằng `gcloud`/`kubectl`,
  kể cả SSH vào jumphost (`gcloud compute ssh ... --command=...`).
- Cuối script in bảng tổng kết; lúc đó bấm **Check my progress** cho cả 5 task.

## Manual steps / lưu ý

- Giá trị ở panel lab (Start Lab): **Custom Security Role**, **Service
  Account**, **Cluster Name**, **Region/Zone**. Script dò được role/SA/zone
  và đối chiếu với danh sách thật trong project; nếu dò sai thì nhập tay giá
  trị ở panel khi được hỏi. Tên cluster không dò được (chưa tạo) nên bắt
  buộc nhập từ panel.
- Task 3: bắt buộc `--condition=None` vì IAM policy của project có
  conditional bindings; custom role phải ghi dạng
  `projects/<PROJECT_ID>/roles/<CUSTOM_SECURITY_ROLE>`.
- Task 4: tránh cluster Regional/Autopilot và mặc định 3 node `pd-balanced`
  — vượt quota SSD/CPU của project lab, cluster sẽ treo. Script dùng zonal,
  1 node, `pd-standard` 50GB đúng hướng dẫn.
- Task 5: cluster dùng private endpoint nên `kubectl` từ Cloud Shell không
  nối được; phải chạy từ `orca-jumphost` với `--internal-ip`. Trên jumphost
  dùng credential có sẵn của VM, **không** `gcloud auth login`.
- Lab chỉ yêu cầu deployment `hello-server`; expose LoadBalancer là tùy
  chọn để test thêm, không cần cho Check.

## Unverified placeholders

- Tên cluster, custom role ID, service account ID và zone cụ thể chỉ hiện
  sau khi Start Lab (trang public để trống các giá trị này). Script dò
  role/SA/zone từ project thật và validate với danh sách thật; tên cluster
  lấy từ panel lab lúc chạy. Nếu panel ghi khác giá trị dò được, ưu tiên panel.

### Congratulations 🎉 for completing the Lab !
