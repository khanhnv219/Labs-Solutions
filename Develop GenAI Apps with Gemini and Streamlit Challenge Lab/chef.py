import logging
import os

import streamlit as st
from google import genai
from google.genai import types

try:
    from google.cloud import logging as cloud_logging

    cloud_logging.Client().setup_logging()
except Exception:
    logging.basicConfig(level=logging.INFO)

# Accept every env-var name the lab has used across versions.
PROJECT_ID = (
    os.environ.get("GCP_PROJECT")
    or os.environ.get("PROJECT")
    or os.environ.get("GOOGLE_CLOUD_PROJECT")
)
REGION = (
    os.environ.get("GCP_REGION")
    or os.environ.get("REGION")
    or os.environ.get("GOOGLE_CLOUD_REGION")
)
# gemini-3.8-flash is served from the global endpoint (and us/eu
# multi-regions), not from a single lab region such as us-east1.
# Keep the model location global even though Cloud Run deploys in REGION.
LOCATION = os.environ.get("GOOGLE_CLOUD_LOCATION") or "global"
MODEL_ID = os.environ.get("MODEL_ID") or "gemini-3.8-flash"


@st.cache_resource
def load_client():
    return genai.Client(vertexai=True, project=PROJECT_ID, location=LOCATION)


def get_gemini_flash_text_response(prompt: str) -> str:
    client = load_client()
    response = client.models.generate_content(
        model=MODEL_ID,
        contents=prompt,
        config=types.GenerateContentConfig(
            temperature=0.8,
            max_output_tokens=2048,
        ),
    )
    return response.text or ""


st.header("Vertex AI Gemini API", divider="gray")
st.write("Using Gemini Flash - Text only model")
st.subheader("AI Chef")

cuisine = st.selectbox(
    "What cuisine do you desire?",
    ("American", "Chinese", "French", "Indian", "Italian", "Japanese", "Mexican", "Turkish"),
    index=None,
    placeholder="Select your desired cuisine.",
)

dietary_preference = st.selectbox(
    "Do you have any dietary preferences?",
    ("Diabetese", "Glueten free", "Halal", "Keto", "Kosher", "Lactose Intolerance", "Paleo", "Vegan", "Vegetarian", "None"),
    index=None,
    placeholder="Select your desired dietary preference.",
)

allergy = st.text_input(
    "Enter your food allergy:  \n\n", key="allergy", value="peanuts"
)

ingredient_1 = st.text_input(
    "Enter your first ingredient:  \n\n", key="ingredient_1", value="ahi tuna"
)

ingredient_2 = st.text_input(
    "Enter your second ingredient:  \n\n", key="ingredient_2", value="chicken breast"
)

ingredient_3 = st.text_input(
    "Enter your third ingredient:  \n\n", key="ingredient_3", value="tofu"
)

# Task 2: Streamlit radio button for the wine preference.
wine = st.radio(
    "What wine do you prefer?\n\n", ["Red", "White", "None"], key="wine", horizontal=True
)

max_output_tokens = 2048

# Task 2: custom Gemini prompt with variables, as specified by the lab.
prompt = f"""I am a Chef.  I need to create {cuisine} \n
recipes for customers who want {dietary_preference} meals. \n
However, don't include recipes that use ingredients with the customer's {allergy} allergy. \n
I have {ingredient_1}, \n
{ingredient_2}, \n
and {ingredient_3} \n
in my kitchen and other ingredients. \n
The customer's wine preference is {wine} \n
Please provide some for meal recommendations.
For each recommendation include preparation instructions,
time to prepare
and the recipe title at the beginning of the response.
Then include the wine paring for each recommendation.
At the end of the recommendation provide the calories associated with the meal
and the nutritional facts.
"""

generate_t2t = st.button("Generate my recipes.", key="generate_t2t")
if generate_t2t and prompt:
    with st.spinner("Generating your recipes using Gemini..."):
        first_tab1, first_tab2 = st.tabs(["Recipes", "Prompt"])
        with first_tab1:
            try:
                response = get_gemini_flash_text_response(prompt)
            except Exception as exc:
                st.error(f"Gemini request failed: {exc}")
                response = ""
            if response:
                st.write("Your recipes:")
                st.write(response)
                logging.info(response)
        with first_tab2:
            st.text(prompt)
