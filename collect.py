"""Один съём цифр для постоянной страницы."""

# Точка входа workflow «Обновить цифры».
from server import export_stats


def main() -> None:
    export_stats()


if __name__ == "__main__":
    main()
