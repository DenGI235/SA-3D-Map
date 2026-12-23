# SA 3D Map

3D-карта штата вместо стандартной карты GTA San Andreas (SA-MP): в меню паузы и на радаре. Скрипт на Lua для MoonLoader.

**[Скачать последнюю версию](https://github.com/DenGI235/SA-3D-Map/releases/latest)**

## Возможности

- карту можно крутить, наклонять и приближать
- зоны банд с сервера, значки сервера, метки игроков
- маршрут по дорогам до метки, на карте и на радаре
- списки мест для Evolve RP, Arizona RP, Advance RP и Samp-RP, свои метки
- круглый или прямоугольный радар, размер и масштаб настраиваются
- автопилот до метки (по умолчанию выключен, на многих серверах запрещён)

## Что нужно

- GTA San Andreas 1.0 US, SA-MP 0.3.7 или лаунчер Arizona RP
- MoonLoader 0.26+, SAMPFUNCS
- [mimgui](https://www.blast.hk/threads/66959/), [SAMP.Lua](https://www.blast.hk/threads/14624/)

## Установка

Скачать архив из [релизов](https://github.com/DenGI235/SA-3D-Map/releases) и кинуть папку `moonloader` в папку с игрой.

> Архив «Source code» и кнопка «Code → Download ZIP» не подойдут: в них нет `world.bin`.

## Что в репозитории

| Файл | Что это |
| --- | --- |
| `moonloader/sa_3d_map.lua` | сам скрипт |
| `moonloader/resource/sa3dmap/places/` | списки мест по серверам |
| `moonloader/resource/sa3dmap/streets.tsv` | названия улиц |
| `moonloader/resource/sa3dmap/roads.bin` | дороги для маршрута и автопилота |
| `moonloader/resource/sa3dmap/state.png` | плоская картинка карты |
| `moonloader/resource/sa3dmap/sun.bin` | крыши и фонари для теней и света |

Модель штата `world.bin` (172 МБ) не помещается в обычный репозиторий GitHub, она есть в архиве релиза.