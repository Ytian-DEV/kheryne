import os
from pydantic_settings import BaseSettings, SettingsConfigDict


def _default_work_dir() -> str:
    if os.name == "nt" and os.path.isdir("D:\\"):
        return "D:/kheryne-ml-env/work"
    return "training_work"


class Settings(BaseSettings):
    supabase_url: str = "https://wxdacmoxlvblmakrwkog.supabase.co"
    supabase_publishable_key: str = "sb_publishable_4RgXahz2RGB2O6LWNa-YvQ_pwhTrWCo"
    supabase_service_key: str = ""
    require_auth: bool = False
    model_version: str = "None"
    detector_model_path: str = "models/detector.onnx"
    classifier_model_path: str = "models/classifier.onnx"
    model_meta_path: str = "models/model_meta.json"
    work_dir: str = _default_work_dir()

    model_config = SettingsConfigDict(env_file=".env", extra="ignore")


settings = Settings()
