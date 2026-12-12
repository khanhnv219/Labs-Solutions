# Create ML Models with BigQuery ML: Challenge Lab || GSP341 ||

- Lab: https://www.skills.google/course_templates/626/labs/612212
- Catalog page: https://www.skills.google/focuses/14294
- Lab version used for this solution: **Manual Last Updated June 18, 2026** (Lab Last Tested June 18, 2026)
- Script marker: `fix2-2026-12-12`

> Lưu ý: bản lab cũ (dataset `bq_dataset`, model Austin bike trips) đã bị Google thay hẳn.
> Bản hiện tại là bài toán phân loại khách e-commerce: dự đoán khách mới có quay lại mua hàng hay không
> (`will_buy_on_return_visit`) trên dữ liệu `data-to-insights.ecommerce.web_analytics`.

## Chạy trong Cloud Shell

Start Lab bằng tài khoản student (cửa sổ Incognito), mở Cloud Shell, rồi chạy:

```bash
curl -LO "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Create%20ML%20Models%20with%20BigQuery%20ML%20Challenge%20Lab/gsp341.sh"
grep -n "fix2-2026-12-12" gsp341.sh
bash gsp341.sh
```

Script hỏi các giá trị chỉ thấy sau khi Start Lab bằng `read -p` (Enter để lấy mặc định tự dò):
Project ID, Dataset ID (`ecommerce`), Location (`US`), cửa sổ evaluate (`20170501`–`20170630`),
cửa sổ predict (`20170701`–`20170731`). Không cần sửa file trước khi chạy.

## Script làm gì (chạy thẳng, không pause)

| Task | Việc script làm |
|---|---|
| Task 1 | Tạo dataset `ecommerce` (US) nếu chưa có; train `customer_classification_model` (logistic_reg, features `bounces`, `time_on_site`; train `20160801`–`20170430`) bằng đúng query trong guide |
| Task 2 | `ML.EVALUATE` model Task 1 trên dữ liệu chưa thấy `20170501`–`20170630` (đúng lưu ý trong guide), in `roc_auc` + xếp loại chất lượng |
| Task 3 | Train `improved_customer_classification_model` thêm features: `latest_ecommerce_progress` (mức checkout), `trafficSource.source/medium` + `channelGrouping` (nguồn traffic), `device.deviceCategory`, `country`, `pageviews`; rồi `ML.EVALUATE` trên cùng cửa sổ `20170501`–`20170630` để so `roc_auc` |
| Task 4 | Train `finalized_classification_model` bằng đúng query trong guide; `ML.PREDICT` cho khách mới trong tháng cuối của dữ liệu (`20170701`–`20170731`), sắp xếp theo `predicted_will_buy_on_return_visit` giảm dần |

Chi tiết kỹ thuật:

- Trước mỗi query thật, script chạy `bq query --dry_run` để bắt lỗi cú pháp/quyền sớm.
- Sau mỗi lần train, script kiểm chứng tên model có thật trong `bq ls -m` của dataset rồi mới evaluate/predict.
- API `bigquery.googleapis.com`: kiểm tra đã bật chưa; nếu chưa, thử bật nhưng **cảnh báo rồi chạy tiếp** nếu bị từ chối quyền `serviceusage.services.enable` (tài khoản student thường không có quyền này, BigQuery thường đã bật sẵn).
- Idempotent: dataset đã có thì bỏ qua, model dùng `CREATE OR REPLACE MODEL`, chạy lại script an toàn.
- Mỗi query dài có bộ đếm thời gian chạy (in tiến trình mỗi 30 giây) và timeout 30 phút.
- Output từng bước lưu trong thư mục `gsp341-output/` (đặc biệt hai file evaluate chứa `roc_auc`).

## Vì sao script không pause giữa chừng

Quy tắc từ 12/12/2026: chỉ pause khi task sau xoá/thay đổi resource khiến task trước không check lại được,
hoặc có bước Console thủ công bắt buộc. Lab này không có trường hợp nào như vậy:

- Cả 3 model (`customer_classification_model`, `improved_customer_classification_model`,
  `finalized_classification_model`) cùng tồn tại trong dataset `ecommerce` tới cuối lab, không task nào xoá model của task trước.
- Evaluate và predict là query đọc, không phá trạng thái để check.
- Không có bước UI thủ công nào ngoài việc bấm **Check my progress**.

Vì vậy script chạy thẳng Task 1 → 4, cuối script in danh sách để bấm Check cả 4 task một lượt.
Bấm check ở cuối còn có lợi: caption check của Task 2 trong guide ghi "Confirm that both machine learning
models have been evaluated" — trạng thái cuối lab (cả hai model đều đã evaluate) thoả mãn cả cách hiểu đó.

## Việc thủ công còn lại

1. Start Lab, mở Cloud Shell, chạy 3 lệnh ở trên, trả lời các prompt (thường chỉ cần Enter).
2. Chờ script chạy xong (train 3 model logistic regression, thường khoảng 10–20 phút tổng cộng).
3. Về trang lab, bấm **Check my progress** cho Task 1, 2, 3, 4.
4. Nếu Task 2 hoặc Task 3 chưa qua dù script đã in `roc_auc`: chờ 1–2 phút rồi bấm lại
   (nhiều học viên báo grader lab này ghi nhận chậm ở Task 2/3). Nếu vẫn không qua, chạy lại
   `bash gsp341.sh` (idempotent) rồi check lại; hoặc mở BigQuery Console chạy lại hai query
   `ML.EVALUATE` trong `gsp341-output/` tương ứng (file SQL nằm trong thư mục tạm script in ra lúc chạy).

## Giá trị chưa xác minh được trước khi Start Lab (unverified placeholders)

- **Project ID**: tự dò từ `gcloud config`, prompt cho sửa — đúng project của lab session.
- **Location `US`**: guide không ghi location; dữ liệu nguồn `data-to-insights.ecommerce` ở US nên dataset/model phải ở US mới train được. Nếu dataset `ecommerce` đã tồn tại ở location khác, script cảnh báo.
- **Cửa sổ predict**: guide chỉ nói "the last 1 month (out of 12 months)", không ghi ngày cụ thể. Dữ liệu gồm 12 tháng (8/2016–7/2017): train 9 tháng đầu (`20160801`–`20170430`), evaluate tháng 10–11 (`20170501`–`20170630`), predict tháng cuối (`20170701`–`20170731`). Từ fix2 các cửa sổ này hardcode, không prompt nữa — bản fix1 cho nhập cửa sổ predict nên có trường hợp predict chạy nhầm cửa sổ train `20160801`–`20170430` và checker Task 4 báo 0 điểm dù query chạy thành công.
- **Cách grader ghi nhận evaluate/predict**: không kiểm chứng được nếu không Start Lab. Script chạy đúng các query `ML.EVALUATE`/`ML.PREDICT` với model và cửa sổ ngày như guide yêu cầu, và in `roc_auc` để đối chiếu (kỳ vọng: baseline ~0.72, improved ~0.91 theo trải nghiệm học viên — chỉ để tham khảo, không phải cam kết).

## Kết quả kỳ vọng

- Task 1: dataset `ecommerce` + model `customer_classification_model` tồn tại.
- Task 2: `ML.EVALUATE` trên `20170501`–`20170630` trả `roc_auc` của baseline.
- Task 3: model improved có thêm các feature ở trên, `roc_auc` cao hơn baseline rõ rệt.
- Task 4: `finalized_classification_model` tồn tại, query predict tháng 7/2017 trả danh sách khách mới kèm `predicted_will_buy_on_return_visit`.


## Task 4 không qua dù ML.PREDICT chạy thành công (fix2)

- Kiểm tra cửa sổ ngày trong query predict: phải là `date BETWEEN '20170701' AND '20170731'` (tháng cuối), không phải cửa sổ train `20160801`–`20170430`. Job chạy DONE và có cột `predicted_will_buy_on_return_visit` vẫn bị checker từ chối nếu sai cửa sổ.
- Không cần train lại: model `ecommerce.finalized_classification_model` đã có thì chỉ chạy lại query predict tháng 7/2017 (script fix2 in sẵn SQL này ở cuối Task 4, hoặc chạy lại toàn bộ script — các bước train dùng `CREATE OR REPLACE MODEL` nên chạy lại an toàn).
- Nếu chạy bằng `bq` vẫn 0 điểm: dán cùng SQL predict vào BigQuery Console, bấm Run, chờ kết quả hiện, rồi bấm Check my progress Task 4 lại.
