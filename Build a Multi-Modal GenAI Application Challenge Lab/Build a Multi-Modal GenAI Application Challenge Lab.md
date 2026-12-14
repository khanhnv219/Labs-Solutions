# Build a Multi-Modal GenAI Application: Challenge Lab || bb-ide-genai-004 ||

> **Manual lab — no script file.** You type/paste two Python functions in the lab's own terminal/notebook and run them yourself. The code blocks below are paste-ready manual steps, not a runnable script deliverable.
> Marker: `fix1-2026-12-14` · Estimated time: **20–30 min** · Credits: No cost · Badge course: 1076 Build Real World AI Applications with Gemini and Imagen
> Lab: focuses/96795 (Build a Multi-Modal GenAI Application: Challenge Lab)

## Scenario

You work at an AI-powered bouquet design company. Build: (1) generate a bouquet image from a text prompt with Imagen, (2) analyze the generated image with Gemini and produce birthday wishes, with streaming enabled.

## Before you start

1. Incognito window → **Start Lab** → sign in with the student account, open the lab terminal/notebook as instructed.
2. Copy YOUR instance values from the lab panel before coding:
   - **Project ID** (or auto-detect: `gcloud config get-value project`)
   - **Region/location** (typically `us-central1` — use the panel value)
   - **Image model**: `imagen-3.0-generate-002` (per current lab text — if your panel names a different Imagen model, use yours)
   - **Text/multimodal model**: `gemini-2.0-flash-001` (per current lab text — if your panel names another Gemini model, use yours)
   - **Expected image filename/path** if the panel specifies one (otherwise `bouquet.png` in the working directory)
3. Check what the lab gives you: if a starter `.py` file or notebook exists, put the functions **in that file** and match its existing imports/SDK style. The two SDK styles below (Vertex AI SDK `vertexai` and unified `google-genai`) are equivalent — use the one your starter file already imports. Do not mix both in one file.
4. Ignore Python dependency version warnings (the lab text says so explicitly).
5. Checkpoint order: Task 1 (image generated + saved) → Task 2 (streamed analysis). Click **Check my progress** after each.

## Task 1. Generate an image by sending a text prompt (~10 min)

Write a function `generate_bouquet_image(prompt)` that calls the Imagen model with the given prompt, generates the image, and stores it locally. Run it with the prompt:

```
Create an image containing a bouquet of 2 sunflowers and 3 roses
```

### Option A — Vertex AI SDK (`vertexai`)

```python
import vertexai
from vertexai.preview.vision_models import ImageGenerationModel

PROJECT_ID = "<YOUR_PROJECT_ID>"   # copy from lab panel
LOCATION = "us-central1"           # copy from lab panel

vertexai.init(project=PROJECT_ID, location=LOCATION)

def generate_bouquet_image(prompt):
    model = ImageGenerationModel.from_pretrained("imagen-3.0-generate-002")
    images = model.generate_images(
        prompt=prompt,
        number_of_images=1,
    )
    images[0].save(location="bouquet.png")
    print("Image saved to bouquet.png")

generate_bouquet_image("Create an image containing a bouquet of 2 sunflowers and 3 roses")
```

### Option B — Unified Google GenAI SDK (`google-genai`)

```python
from google import genai
from google.genai import types

PROJECT_ID = "<YOUR_PROJECT_ID>"   # copy from lab panel
LOCATION = "us-central1"           # copy from lab panel

client = genai.Client(vertexai=True, project=PROJECT_ID, location=LOCATION)

def generate_bouquet_image(prompt):
    result = client.models.generate_images(
        model="imagen-3.0-generate-002",
        prompt=prompt,
        config=types.GenerateImagesConfig(number_of_images=1),
    )
    result.generated_images[0].image.save("bouquet.png")
    print("Image saved to bouquet.png")

generate_bouquet_image("Create an image containing a bouquet of 2 sunflowers and 3 roses")
```

Then:

1. Run the file/cells. Confirm `bouquet.png` exists locally (`ls -l bouquet.png` — non-trivial file size).
2. Click **Check my progress** — Task 1.

**Pitfalls:** Function name must be exactly `generate_bouquet_image` and it must actually be **called** with the exact prompt above (defining without calling generates nothing). Model ID must match your panel (`imagen-3.0-generate-002` current). If you get a location error, your LOCATION differs from the panel — fix it, don't switch models. Safety-filter rejections on this prompt are rare; if one occurs, re-run once (generation is stochastic).

## Task 2. Analyze the saved image by using a multimodal model (~10 min)

Write `analyze_bouquet_image(image_path)`: takes the image path, sends the image plus a text prompt asking for birthday wishes based on the image, with **streaming enabled**, and prints the streamed response.

### Option A — Vertex AI SDK (`vertexai`)

```python
import vertexai
from vertexai.generative_models import GenerativeModel, Part

PROJECT_ID = "<YOUR_PROJECT_ID>"   # copy from lab panel
LOCATION = "us-central1"           # copy from lab panel

vertexai.init(project=PROJECT_ID, location=LOCATION)

def analyze_bouquet_image(image_path):
    model = GenerativeModel("gemini-2.0-flash-001")
    with open(image_path, "rb") as f:
        image_part = Part.from_data(data=f.read(), mime_type="image/png")
    prompt = "Based on this bouquet image, generate birthday wishes for the recipient."
    responses = model.generate_content(
        [image_part, prompt],
        stream=True,
    )
    for response in responses:
        print(response.text, end="")
    print()

analyze_bouquet_image("bouquet.png")
```

### Option B — Unified Google GenAI SDK (`google-genai`)

```python
from google import genai
from google.genai import types
from PIL import Image

PROJECT_ID = "<YOUR_PROJECT_ID>"   # copy from lab panel
LOCATION = "us-central1"           # copy from lab panel

client = genai.Client(vertexai=True, project=PROJECT_ID, location=LOCATION)

def analyze_bouquet_image(image_path):
    image = Image.open(image_path)
    prompt = "Based on this bouquet image, generate birthday wishes for the recipient."
    for chunk in client.models.generate_content_stream(
        model="gemini-2.0-flash-001",
        contents=[image, prompt],
    ):
        print(chunk.text, end="")
    print()

analyze_bouquet_image("bouquet.png")
```

Then:

1. Run it. You should see birthday-wish text stream in, referencing the bouquet (sunflowers/roses).
2. Click **Check my progress** — Task 2.

**Pitfalls:** Streaming must be ON (`stream=True` / `generate_content_stream`) — a plain non-streaming call can fail the check even with correct output text. The image input must be the file Task 1 saved (same path/name — if your panel specified a different filename, use that name in both tasks). The prompt must ask for **birthday wishes based on the image** (multimodal: image + text together, not text alone). If the checker inspects printed output, keep the `print` of every streamed chunk.

## Finish

Both checkpoints green = 100%. End the lab. If Task 2's check stays red while output looks right, verify in order: streaming enabled → correct Gemini model ID from panel → image path matches Task 1's saved file → function actually called.
