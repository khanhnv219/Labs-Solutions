# Inspect Rich Documents with Gemini Multimodality and Multimodal RAG: Challenge Lab || [GSP520](https://www.skills.google/focuses/87625?parent=catalog) ||

> **Challenge lab** trên **Vertex AI Workbench (JupyterLab)** — model **`gemini-2.0-flash-001`**, video `gs://spls/gsp520/google-pixel-8-pro.mp4`, multimodal RAG trên PDF trong `Google_Branding/`. Lab tested **Oct 2026**.

Không có bash “one-click 100%”: grader cần notebook chạy đúng và **Save** trước mỗi checkpoint. Repo cung cấp **notebook đã điền đủ ô “COMPLETE THE MISSING PART”** + script prep API/assets.

## Checkpoints (Check my progress)

| # | Checkpoint trên Skills | Làm trong notebook |
|---|------------------------|-------------------|
| 1 | Image understanding across multiple images | **Task 1.1** — `contents` 2 ảnh + prompt, `generate_content`, in response |
| 2 | Similarities/Differences between images | **Task 1.2** — `GenerationConfig`, so sánh ảnh Ask_first_3 / Dont_do_this_3 |
| 3 | Generate a video description **and** retrieve extra information beyond the video | **Task 1.3 → 1.6** (cùng video `google-pixel-8-pro.mp4`), đặc biệt **1.6** trước khi bấm check |
| 4 | Multimodal RAG | **Task 2.1 → 2.5** — metadata PDF, `get_similar_text_from_query`, `get_gemini_response` + citations |

## Bước 1 — Mở lab & Workbench

1. **Start lab** → **Open console** (incognito).
2. **Navigation menu** → **Gemini Platform** → **Notebooks** → **Workbench**.
3. Mở instance lab → **Open JupyterLab**.
4. Mở file notebook lab (tên do lab cấp) hoặc notebook solution bên dưới.

## Bước 2 — Prep (terminal)

Chạy trong **Cloud Shell** hoặc **Terminal trong JupyterLab** (có `gcloud`):

```
curl -LO https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/refs/heads/main/Inspect%20Rich%20Documents%20with%20Gemini%20Multimodality%20and%20Multimodal%20RAG%20Challenge%20Lab/gsp520.sh

sudo chmod +x gsp520.sh

./gsp520.sh
```

Hoặc chỉ tải notebook solution:

```
curl -LO https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/refs/heads/main/Inspect%20Rich%20Documents%20with%20Gemini%20Multimodality%20and%20Multimodal%20RAG%20Challenge%20Lab/inspect_rich_documents_w_gemini_multimodality_and_multimodal_rag-v1.0.0.ipynb
```

## Bước 3 — Chạy notebook (thứ tự bắt buộc)

1. **Kernel:** Python 3 (Local).
2. **Setup (4 ô đầu):** `%pip install` → **Restart kernel** → đợi kernel sẵn sàng.
3. **PROJECT_ID / LOCATION:** cell dùng `gcloud config` + metadata region (đã có trong notebook solution).
4. **`vertexai.init(project=..., location=...)`**.
5. **Task 1:** mọi cell `RUN THIS CELL AS IS` + `COMPLETE THE MISSING PART` — đã điền sẵn trong repo.
6. **Task 2:** cell tải `utils/intro_multimodal_rag_utils.py` + `gcloud storage rsync` / `gsutil rsync` `gs://spls/gsp520` → **`get_document_metadata`** (vài phút) → RAG đến **2.5**.

### Lỗi thường gặp

- **401/403:** Vertex AI → **Dashboard** → **Enable all recommended APIs**, chạy lại cell.
- **429:** đợi **60 giây**, chạy lại cell.
- **Video:** URI phải là `gs://spls/gsp520/google-pixel-8-pro.mp4`, `mime_type="video/mp4"`.
- **Task 2 PDF path:** `pdf_folder_path = "Google_Branding/"` sau khi rsync asset về thư mục notebook.
- Trước **Check my progress:** **File → Save Notebook** (hoặc Ctrl+S).

## Đáp án nhanh (nếu tự điền tay)

**Task 1.1 `contents`:** `[instructions, image_ask_first_1, prompt1, image_dont_do_this_1, prompt2]`  
**Task 1.2 `contents`:** `[prompt1, image_ask_first_3, prompt2, image_dont_do_this_3, prompt3]`  
**Task 1.2 `generation_config`:** `temperature=0.0, top_p=0.8, top_k=40, candidate_count=1, max_output_tokens=2048`  
**Video tasks:** `contents = [prompt, video]` với `Part.from_uri(uri="gs://spls/gsp520/google-pixel-8-pro.mp4", mime_type="video/mp4")`  
**Task 2.1:** `get_document_metadata(multimodal_model, pdf_folder_path, image_save_dir="images", image_description_prompt=..., embedding_size=1408)`  
**Task 2.3:** `get_similar_text_from_query(query, text_metadata_df, column_name="text_embedding_chunk", top_n=10, chunk_text=True)`  
**Task 2.4:** `context_text` list → `final_context_text = "\n".join(context_text)`  
**Task 2.5:** `Markdown(get_gemini_response(multimodal_model, model_input=[prompt], stream=True, generation_config=...))`

## 🔑 Video [here](https://youtu.be/wl3ZQ7XK2Fw)

# [Cloud Wala Banda](https://www.youtube.com/@cloudwalabanda)