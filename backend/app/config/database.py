from sqlalchemy import create_engine
from sqlalchemy.orm import sessionmaker, declarative_base
from app.config.settings import settings

if settings.DATABASE_URL.startswith("sqlite"):
    options = {"connect_args": {"check_same_thread": False}}
else:
    # More than the 40 request threads, and well below MySQL's default limit of 151.
    # MySQL's default isolation also locks the gap around a row that does not exist yet,
    # so two students starting a payment together could deadlock.
    options = {"pool_size": 20, "max_overflow": 30, "isolation_level": "READ COMMITTED"}

engine = create_engine(settings.DATABASE_URL, pool_pre_ping=True, **options)

SessionLocal = sessionmaker(autocommit=False, autoflush=False, bind=engine)

Base = declarative_base()
