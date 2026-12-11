# Inspect Rich Documents with Gemini Multimodality and Multimodal RAG: Challenge Lab || [GSP520](https://www.skills.google/focuses/87625?parent=catalog) ||

> **Challenge lab** on **Vertex AI Workbench (JupyterLab)** — model **`gemini-2.0-flash-001`**, video `gs://spls/gsp520/google-pixel-8-pro.mp4`, multimodal RAG over PDFs under `Google_Branding/`. Lab last tested **Oct 2026**.

There is no bash “one-click 100%”: the grader expects a **saved notebook** with cells executed correctly before each checkpoint. This repo ships a **notebook with all “COMPLETE THE MISSING PART” cells filled** plus a prep script for APIs and assets.

## Checkpoints (Check my progress)

| # | Skills checkpoint | Notebook section |
|---|-------------------|------------------|
| 1 | Image understanding across multiple images | **Task 1.1** — two images + prompts, `generate_content`, print response |
| 2 | Similarities/Differences between images | **Task 1.2** — `GenerationConfig`, compare Ask_first_3 / Dont_do_this_3 |
| 3 | Generate a video description **and** retrieve extra information beyond the video | **Task 1.3 → 1.6** (same `google-pixel-8-pro.mp4`); run through **1.6** before checking |
| 4 | Multimodal RAG | **Task 2.1 → 2.5** — PDF metadata, `get_similar_text_from_query`, `get_gemini_response` + citations |

## Step 1 — Open the lab and Workbench

1. **Start lab** → **Open console** (incognito).
2. **Navigation menu** → **Gemini Platform** → **Notebooks** → **Workbench**.
3. Open the lab instance → **Open JupyterLab**.
4. Open the lab-provided notebook or the solution notebook below.

## Step 2 — Prep (terminal)

Run in **Cloud Shell** or **JupyterLab Terminal** (with `gcloud`):

```
curl -LO https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/refs/heads/main/Inspect%20Rich%20Documents%20with%20Gemini%20Multimodality%20and%20Multimodal%20RAG%20Challenge%20Lab/gsp520.sh

sudo chmod +x gsp520.sh

./gsp520.sh
```

Or download only the solution notebook:

```
curl -LO https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/refs/heads/main/Inspect%20Rich%20Documents%20with%20Gemini%20Multimodality%20and%20Multimodal%20RAG%20Challenge%20Lab/inspect_rich_documents_w_gemini_multimodality_and_multimodal_rag-v1.0.0.ipynb
```

## Step 3 — Run the notebook (required order)

1. **Kernel:** Python 3 (Local).
2. **Setup (first four cells):** `%pip install` → **Restart kernel** → wait until the kernel is ready.
3. **PROJECT_ID / LOCATION:** cell uses `gcloud config` + project metadata (pre-filled in the solution notebook).
4. **`vertexai.init(project=..., location=...)`**.
5. **Task 1:** every `RUN THIS CELL AS IS` and `COMPLETE THE MISSING PART` cell (pre-filled in repo).
6. **Task 2:** download `utils/intro_multimodal_rag_utils.py` + `gcloud storage rsync` / `gsutil rsync` `gs://spls/gsp520` → **`get_document_metadata`** (several minutes) → RAG through **2.5**.

### Common issues

- **401/403:** Vertex AI → **Dashboard** → **Enable all recommended APIs**, re-run the cell.
- **429:** wait **60 seconds**, re-run the cell.
- **Video:** URI must be `gs://spls/gsp520/google-pixel-8-pro.mp4`, `mime_type="video/mp4"`.
- **Task 2 PDF path:** `pdf_folder_path = "Google_Branding/"` after rsyncing assets into the notebook directory.
- Before **Check my progress:** **File → Save Notebook** (Ctrl+S).

## Quick answers (if filling cells manually)

**Task 1.1 `contents`:** `[instructions, image_ask_first_1, prompt1, image_dont_do_this_1, prompt2]`  
**Task 1.2 `contents`:** `[prompt1, image_ask_first_3, prompt2, image_dont_do_this_3, prompt3]`  
**Task 1.2 `generation_config`:** `temperature=0.0, top_p=0.8, top_k=40, candidate_count=1, max_output_tokens=2048`  
**Video tasks:** `contents = [prompt, video]` with `Part.from_uri(uri="gs://spls/gsp520/google-pixel-8-pro.mp4", mime_type="video/mp4")`  
**Task 2.1:** `get_document_metadata(multimodal_model, pdf_folder_path, image_save_dir="images", image_description_prompt=..., embedding_size=1408)`  
**Task 2.3:** `get_similar_text_from_query(query, text_metadata_df, column_name="text_embedding_chunk", top_n=10, chunk_text=True)`  
**Task 2.4:** `context_text` list → `final_context_text = "\n".join(context_text)`  
**Task 2.5:** `Markdown(get_gemini_response(multimodal_model, model_input=[prompt], stream=True, generation_config=...))`

## 🔑 Video [here](https://youtu.be/wl3ZQ7XK2Fw)

# [Cloud Wala Banda](https://www.youtube.com/@cloudwalabanda)