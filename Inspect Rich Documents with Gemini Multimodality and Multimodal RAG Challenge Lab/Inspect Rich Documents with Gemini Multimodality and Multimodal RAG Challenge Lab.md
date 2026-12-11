# Inspect Rich Documents with Gemini Multimodality and Multimodal RAG: Challenge Lab || [GSP520](https://www.skills.google/focuses/87625?parent=catalog) ||

> **Challenge lab** on **Vertex AI Workbench (JupyterLab)** using the **`google-genai`** SDK, model **`gemini-3.5-flash-lite`**, **`LOCATION = "global"`**, video `gs://spls/gsp520/google-pixel-8-pro.mp4`, and multimodal RAG over PDFs under `Google_Branding/`.

The grader validates the **lab-provided notebook** (`inspect_rich_documents_w_gemini_multimodality_and_multimodal_rag.ipynb` in your Jupyter home). Do **not** replace it with the old **`v1.0.0`** solution (Vertex AI `GenerativeModel` / `gemini-2.0-flash-001`); checkpoints will fail.

This repo ships a **filled notebook** for the current lab plus `gsp520_patch_notebook.py` to fill `ENTER YOUR CODE HERE` cells in your copy of the official file.

## Checkpoints (Check my progress)

| # | Skills checkpoint | Notebook section |
|---|-------------------|------------------|
| 1 | Image understanding across multiple images | **Task 1.1** — `client.models.generate_content_stream`, print response |
| 2 | Similarities/Differences between images | **Task 1.2** — `types.GenerateContentConfig`, two comparison images |
| 3 | Video description + information beyond the video | **Task 1.3 → 1.6** (`google-pixel-8-pro.mp4`); check after **1.6** |
| 4 | Multimodal RAG | **Task 2.1 → 2.5** — `get_document_metadata`, `get_similar_text_from_query`, `get_gemini_response` |

## Step 1 — Open the lab and Workbench

1. **Start lab** → **Open console** (incognito).
2. **Navigation menu** → **Gemini Platform** → **Notebooks** → **Workbench**.
3. Open the lab instance → **Open JupyterLab**.
4. Open **`inspect_rich_documents_w_gemini_multimodality_and_multimodal_rag.ipynb`** from the lab (Jupyter home).

## Step 2 — Prep (terminal)

Run in **Cloud Shell** or **JupyterLab Terminal**:

```
curl -LO https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/refs/heads/main/Inspect%20Rich%20Documents%20with%20Gemini%20Multimodality%20and%20Multimodal%20RAG%20Challenge%20Lab/gsp520.sh

chmod +x gsp520.sh

./gsp520.sh
```

The script enables APIs, syncs `gs://spls/gsp520`, downloads the filled notebook, and **patches the lab notebook in `~/`** when that file exists.

Manual patch only:

```
curl -LO .../gsp520_patch_notebook.py
python3 gsp520_patch_notebook.py ~/inspect_rich_documents_w_gemini_multimodality_and_multimodal_rag.ipynb
```

## Step 3 — Run the notebook (required order)

1. **Kernel:** Python 3 (Local).
2. **Setup:** `%pip install google-genai` → **Restart kernel**.
3. **PROJECT_ID / LOCATION:** `gcloud config get-value project` and **`LOCATION = "global"`** (solution / patch sets this).
4. **Initialize:** `genai.Client(enterprise=True, ...)` and `utils.set_global_client(client)`.
5. **Task 1:** `generate_content_stream(model=multimodal_model, contents=...)` — not `GenerativeModel.generate_content`.
6. **Task 2:** use bundled `utils/intro_multimodal_rag_utils.py`, rsync assets, run **`get_document_metadata`** (several minutes), finish **2.5**.

### Common issues

- **401/403:** **Agent Platform** → **Dashboard** → **Enable all recommended APIs**, re-run the cell.
- **429:** wait **60 seconds**, re-run.
- **TypeError on PIL images / vertexai in traceback:** you are on the **old notebook** or `responses` still uses Vertex `GenerativeModel` — switch to **google-genai** stream API.
- **Video:** `Part.from_uri(file_uri="gs://spls/gsp520/google-pixel-8-pro.mp4", mime_type="video/mp4")`.
- **Task 2 PDF path:** `pdf_folder_path = "Google_Branding/"` after rsync.
- Before **Check my progress:** **File → Save Notebook** (Ctrl+S).

## Quick answers (manual fill)

**Task 1.1 `contents`:** `[instructions, image_ask_first_1, prompt1, image_dont_do_this_1, prompt2]`  
**Stream:** `responses = client.models.generate_content_stream(model=multimodal_model, contents=contents)`  
**Task 1.2 `generation_config`:** `types.GenerateContentConfig(temperature=0.0, top_p=0.8, top_k=40, candidate_count=1, max_output_tokens=2048)`  
**Video:** `contents = [prompt, video]`  
**Task 2 imports:** `from utils.intro_multimodal_rag_utils import ...`  
**Task 2.1:** `get_document_metadata(multimodal_model, pdf_folder_path, image_save_dir="images", image_description_prompt=..., embedding_size=1408)`  
**Task 2.5:** `generation_config=types.GenerateContentConfig(temperature=0.2, max_output_tokens=2048)` — not Vertex `GenerationConfig`.

## 🔑 Video [here](https://youtu.be/wl3ZQ7XK2Fw)

# [Cloud Wala Banda](https://www.youtube.com/@cloudwalabanda)