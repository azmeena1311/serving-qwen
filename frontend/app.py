"""Streamlit chat UI for Qwen served by vLLM.

Talks to vLLM through its OpenAI-compatible API at VLLM_BASE_URL
(the Helm chart sets it to http://qwen-chat-vllm:8000/v1).
"""

import os

import streamlit as st
from openai import OpenAI

VLLM_BASE_URL = os.environ.get("VLLM_BASE_URL", "http://localhost:8000/v1")


@st.cache_resource
def vllm_client(base_url: str) -> OpenAI:
    return OpenAI(base_url=base_url, api_key=os.environ.get("VLLM_API_KEY", "none"))


def stream_reply(client, model_id, messages, max_tokens, temperature):
    stream = client.chat.completions.create(
        model=model_id,
        messages=messages,
        max_tokens=max_tokens,
        temperature=temperature,
        top_p=0.9,
        stream=True,
    )
    for chunk in stream:
        if chunk.choices and chunk.choices[0].delta.content:
            yield chunk.choices[0].delta.content


st.set_page_config(page_title="Chat with Qwen", page_icon="💬")
st.title("💬 Chat with Qwen")

client = vllm_client(VLLM_BASE_URL)

with st.sidebar:
    try:
        served = [m.id for m in client.models.list().data]
    except Exception as e:
        st.error(f"Can't reach vLLM at {VLLM_BASE_URL}: {e}")
        st.stop()
    model_id = st.selectbox("Model", served)
    st.caption(f"vLLM at `{VLLM_BASE_URL}`")
    system_prompt = st.text_area("System prompt", "You are a helpful assistant.")
    temperature = st.slider("Temperature", 0.0, 1.5, 0.7, 0.1)
    max_tokens = st.slider("Max reply length (tokens)", 64, 2048, 512, 64)
    if st.button("Clear chat"):
        st.session_state.messages = []

if "messages" not in st.session_state:
    st.session_state.messages = []

for msg in st.session_state.messages:
    with st.chat_message(msg["role"]):
        st.markdown(msg["content"])

if user_text := st.chat_input("Ask Qwen something..."):
    st.session_state.messages.append({"role": "user", "content": user_text})
    with st.chat_message("user"):
        st.markdown(user_text)

    history = [{"role": "system", "content": system_prompt}] + st.session_state.messages
    with st.chat_message("assistant"):
        reply = st.write_stream(stream_reply(client, model_id, history, max_tokens, temperature))
    st.session_state.messages.append({"role": "assistant", "content": reply})
