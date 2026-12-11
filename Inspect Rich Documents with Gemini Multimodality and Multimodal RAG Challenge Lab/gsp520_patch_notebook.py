#!/usr/bin/env python3
"""Fill GSP520 official notebook placeholders (google-genai SDK)."""
from __future__ import annotations

import json
import sys
from pathlib import Path

DISPLAY_BLOCK = '''print("-------Prompt-------")
print_multimodal_prompt(contents)

print("\\n-------Response-------")
for chunk in responses:
    if chunk.text:
        print(chunk.text, end="")'''

PROJECT_CELL = '''# "RUN THIS CELL AS IS"

import subprocess

PROJECT_ID = subprocess.check_output(
    ["gcloud", "config", "get-value", "project"], text=True
).strip()
LOCATION = "global"

print(f"Your project ID is: {PROJECT_ID}")
print(f"Your location is: {LOCATION}")'''

CELL_SOURCE: dict[str, str] = {
    "d81ca78d-1320-49dd-8c43-3d5608f47c61": PROJECT_CELL,
    "e390c4b4": """# "COMPLETE THE MISSING PART AND RUN THIS CELL"

contents = [
    instructions,
    image_ask_first_1,
    prompt1,
    image_dont_do_this_1,
    prompt2,
]""",
    "7156c265": """# "COMPLETE THE MISSING PART AND RUN THIS CELL"

responses = client.models.generate_content_stream(
    model=multimodal_model,
    contents=contents,
)""",
    "dc92127e": f"""# "COMPLETE THE MISSING PART AND RUN THIS CELL"

{DISPLAY_BLOCK}""",
    "420a9d34": """# "COMPLETE THE MISSING PART AND RUN THIS CELL"

contents = [prompt1, image_ask_first_3, prompt2, image_dont_do_this_3, prompt3]""",
    "3bdc9ef8": """# "COMPLETE THE MISSING PART AND RUN THIS CELL"

generation_config = types.GenerateContentConfig(
    temperature=0.0,
    top_p=0.8,
    top_k=40,
    candidate_count=1,
    max_output_tokens=2048,
)""",
    "74696b35": """# "COMPLETE THE MISSING PART AND RUN THIS CELL"

responses = client.models.generate_content_stream(
    model=multimodal_model,
    contents=contents,
    config=generation_config,
)""",
    "28236144": f"""# "COMPLETE THE MISSING PART AND RUN THIS CELL"

{DISPLAY_BLOCK}""",
    "8b12f7b5": """# "COMPLETE THE MISSING PART AND RUN THIS CELL"

contents = [prompt, video]""",
    "17e1a6e9": """# "COMPLETE THE MISSING PART AND RUN THIS CELL"

responses = client.models.generate_content_stream(
    model=multimodal_model,
    contents=contents,
)""",
    "ef32b772": f"""# "COMPLETE THE MISSING PART AND RUN THIS CELL"

{DISPLAY_BLOCK}""",
    "ab39bda2": """# "COMPLETE THE MISSING PART AND RUN THIS CELL"

contents = [prompt, video]""",
    "442a83c5": """# "COMPLETE THE MISSING PART AND RUN THIS CELL"

responses = client.models.generate_content_stream(
    model=multimodal_model,
    contents=contents,
)""",
    "b6cba353": f"""# "COMPLETE THE MISSING PART AND RUN THIS CELL"

{DISPLAY_BLOCK}""",
    "37f7cb3a": """# "COMPLETE THE MISSING PART AND RUN THIS CELL"

contents = [prompt, video]""",
    "6dea2a83": """# "COMPLETE THE MISSING PART AND RUN THIS CELL"

responses = client.models.generate_content_stream(
    model=multimodal_model,
    contents=contents,
)""",
    "d993e0c8": f"""# "COMPLETE THE MISSING PART AND RUN THIS CELL"

{DISPLAY_BLOCK}""",
    "3ec4cd5e": """# "COMPLETE THE MISSING PART AND RUN THIS CELL"

contents = [prompt, video]""",
    "65bb93f7": """# "COMPLETE THE MISSING PART AND RUN THIS CELL"

responses = client.models.generate_content_stream(
    model=multimodal_model,
    contents=contents,
)""",
    "c492f1f0": f"""# "COMPLETE THE MISSING PART AND RUN THIS CELL"

{DISPLAY_BLOCK}""",
    "ca9d2331": """# "COMPLETE THE MISSING PART AND RUN THIS CELL"

text_metadata_df, image_metadata_df = get_document_metadata(
    multimodal_model,
    pdf_folder_path,
    image_save_dir="images",
    image_description_prompt=image_description_prompt,
    embedding_size=1408,
)

print("\\n\\n --- Completed processing. ---")""",
    "3f471508-1a38-4e3b-a4be-47e82acaf54b": """# "COMPLETE THE MISSING PART AND RUN THIS CELL"

text_metadata_df.head()""",
    "c4580d12-94a1-4e1b-8ff6-587916c85241": """# "COMPLETE THE MISSING PART AND RUN THIS CELL"

from utils.intro_multimodal_rag_utils import (
    get_similar_text_from_query,
    print_text_to_text_citation,
    get_similar_image_from_query,
    print_text_to_image_citation,
    get_gemini_response,
    display_images,
)""",
    "cfbc25d9-2d7e-433e-a5df-8d38eae9e75f": """# "COMPLETE THE MISSING PART AND RUN THIS CELL"

matching_results_chunks_data = get_similar_text_from_query(
    query,
    text_metadata_df,
    column_name="text_embedding_chunk",
    top_n=10,
    chunk_text=True,
)""",
    "d5d72676-9721-4ade-9342-5ffa4dec45ed": """# "COMPLETE THE MISSING PART AND RUN THIS CELL"

print_text_to_text_citation(
    matching_results_chunks_data,
    print_top=False,
    chunk_text=True,
)""",
    "e1595d30": """# "COMPLETE THE MISSING PART AND RUN THIS CELL"

context_text = list()""",
    "9aeddeea": """# "COMPLETE THE MISSING PART AND RUN THIS CELL"

for key, value in matching_results_chunks_data.items():
    context_text.append(value["chunk_text"])""",
    "dc954cd7": """# "COMPLETE THE MISSING PART AND RUN THIS CELL"

final_context_text = "\\n".join(context_text)""",
    "bebe99d9": """# "COMPLETE THE MISSING PART AND RUN THIS CELL"

display(
    Markdown(
        get_gemini_response(
            multimodal_model,
            model_input=[prompt],
            stream=True,
            generation_config=types.GenerateContentConfig(
                temperature=0.2,
                max_output_tokens=2048,
            ),
        )
    )
)""",
}

VIDEO_URI = "gs://spls/gsp520/google-pixel-8-pro.mp4"


def patch_notebook(nb_path: Path) -> None:
    with nb_path.open(encoding="utf-8") as f:
        nb = json.load(f)

    for cell in nb["cells"]:
        if cell["cell_type"] != "code":
            continue
        cid = cell.get("id", "")
        if cid in CELL_SOURCE:
            cell["source"] = [
                line + "\n" for line in CELL_SOURCE[cid].splitlines()
            ]
            if cell["source"] and not CELL_SOURCE[cid].endswith("\n"):
                pass
            # drop trailing newline on last line to match nbformat style
            if cell["source"]:
                cell["source"][-1] = cell["source"][-1].rstrip("\n")
        cell["execution_count"] = None
        cell["outputs"] = []

        src = "".join(cell.get("source", []))
        if "INSERT VIDEO URI FROM PREVIOUS TASK" in src:
            cell["source"] = [
                s.replace("INSERT VIDEO URI FROM PREVIOUS TASK", VIDEO_URI)
                for s in cell["source"]
            ]
        if "INSERT CORRECT CLASS NAME" in src:
            cell["source"] = [
                s.replace("INSERT CORRECT CLASS NAME", "Part") for s in cell["source"]
            ]
        if "INSERT CORRECT MIME TYPE" in src:
            cell["source"] = [
                s.replace("INSERT CORRECT MIME TYPE", "video/mp4")
                for s in cell["source"]
            ]

        cell.pop("execution", None)

    with nb_path.open("w", encoding="utf-8") as f:
        json.dump(nb, f, indent=1)
        f.write("\n")


if __name__ == "__main__":
    target = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(
        "inspect_rich_documents_w_gemini_multimodality_and_multimodal_rag.ipynb"
    )
    patch_notebook(target)
    print(f"Patched {target}")