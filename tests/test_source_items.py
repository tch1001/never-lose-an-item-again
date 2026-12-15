import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

from httpx import ASGITransport, AsyncClient

from item_memory.api import create_app
from item_memory.catalog import CatalogStore


class SourceItemsTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.store = CatalogStore(self.root)
        self.client = AsyncClient(transport=ASGITransport(app=create_app(self.root)), base_url="http://test")
        self.addAsyncCleanup(self.client.aclose)

    def source(self, **kwargs):
        return self.store.create_source("fixture", recorded_at="2026-12-01T00:00:00Z", **kwargs)["id"]

    def sighting(self, source_id, crop, *, offset=0, label="Cup", category="Kitchen", embedding=(1.0, 0.0)):
        return self.store.record_sighting(source_id, {
            "label": label, "category": category, "embedding": list(embedding),
            "bbox": [0.1, 0.2, 0.4, 0.5], "crop_path": f"evidence/{crop}.png",
        }, video_time_seconds=offset)

    async def page(self, source_id):
        response = await self.client.get(f"/api/sources/{source_id}/items")
        self.assertEqual(response.status_code, 200, response.text)
        return response.json()

    async def test_unknown_source_returns_404(self):
        self.source(status="complete")
        self.assertIsNone(self.store.list_source_items("missing"))
        response = await self.client.get("/api/sources/missing/items")
        self.assertEqual(response.status_code, 404)
        self.assertEqual(response.json(), {"detail": "Source not found."})

    async def test_known_empty_sources_return_empty_page(self):
        self.sighting(self.source(status="complete"), "unrelated")
        for kind in ("video", "live"):
            for status in ("queued", "processing", "complete", "failed"):
                with self.subTest(kind=kind, status=status):
                    source_id = self.source(kind=kind, status=status)
                    self.assertEqual(await self.page(source_id), {"items": [], "categories": [], "total": 0})

    async def test_distinct_items_include_current_catalog_summaries(self):
        source_id = self.source(status="complete")
        other_source = self.source(status="complete")
        cup = self.sighting(source_id, "cup-first")
        repeated = self.sighting(source_id, "cup-second", offset=2)
        latest = self.sighting(other_source, "cup-latest", offset=60)
        self.assertEqual({cup["item_id"], repeated["item_id"], latest["item_id"]}, {cup["item_id"]})
        bowl = self.sighting(source_id, "bowl", offset=3, label="Bowl")
        keys = self.sighting(source_id, "keys", offset=4, label="Keys", category="keys & wallets")
        self.sighting(other_source, "chair", offset=90, label="Chair", category="Furniture")

        page = await self.page(source_id)
        expected_items = [self.store.get_item(sighting["item_id"])["item"] for sighting in (cup, keys, bowl)]
        self.assertEqual(page, {"items": expected_items, "categories": ["keys & wallets", "Kitchen"], "total": 3})
        self.assertEqual(page["items"][0]["sighting_count"], 3)
        self.assertEqual(page["items"][0]["thumbnail_url"], "/media/evidence/cup-latest.png")
        self.assertEqual(page["items"][0]["last_seen"], "2026-12-01T00:01:00.000000+00:00")
        self.assertEqual(self.store.get_source(source_id)["item_count"], page["total"])

    async def test_rename_category_and_review_edits_are_current(self):
        source_id = self.source(kind="live", status="complete")
        item_id = self.sighting(source_id, "original")["item_id"]
        self.assertEqual((await self.page(source_id))["items"][0]["name"], "Cup")
        response = await self.client.patch(f"/api/items/{item_id}", json={
            "name": "My café mug", "category": "Favorites", "reviewed": True,
        })
        self.assertEqual(response.status_code, 200, response.text)
        self.assertEqual(await self.page(source_id), {
            "items": [response.json()], "categories": ["Favorites"], "total": 1,
        })
        self.sighting(source_id, "after-edit", offset=2)
        item = (await self.page(source_id))["items"][0]
        self.assertEqual((item["name"], item["category"], item["reviewed"], item["sighting_count"]),
                         ("My café mug", "Favorites", True, 2))
        self.assertEqual(CatalogStore(self.root).list_source_items(source_id), await self.page(source_id))

    async def test_merge_within_source_deduplicates_and_preserves_target_edits(self):
        source_id = self.source(status="complete")
        target_id = self.sighting(source_id, "target")["item_id"]
        duplicate_id = self.sighting(source_id, "duplicate")["item_id"]
        self.assertNotEqual(target_id, duplicate_id)
        self.assertEqual((await self.page(source_id))["total"], 2)
        self.store.edit_item(target_id, name="Breakfast cup", category="Favorites", reviewed=True)
        response = await self.client.post(f"/api/items/{duplicate_id}/merge", json={"target_item_id": target_id})
        self.assertEqual(response.status_code, 200, response.text)
        self.assertEqual(await self.page(source_id), {
            "items": [response.json()], "categories": ["Favorites"], "total": 1,
        })
        self.assertEqual(response.json()["sighting_count"], 2)
        self.assertEqual(response.json()["name"], "Breakfast cup")
        self.assertTrue(response.json()["reviewed"])
        self.assertEqual((await self.client.get(f"/api/items/{duplicate_id}")).status_code, 404)
        self.assertEqual(self.store.get_source(source_id)["item_count"], 1)

    async def test_merge_across_sources_follows_surviving_identity(self):
        original_source = self.source(kind="live", status="complete")
        target_source = self.source(status="complete")
        original_id = self.sighting(original_source, "original")["item_id"]
        target_id = self.sighting(target_source, "target", embedding=(0.0, 1.0))["item_id"]
        self.assertNotEqual(original_id, target_id)
        self.store.edit_item(target_id, name="Keepsake", category="Personal", reviewed=True)
        response = await self.client.post(f"/api/items/{original_id}/merge", json={"target_item_id": target_id})
        self.assertEqual(response.status_code, 200, response.text)
        expected = {"items": [response.json()], "categories": ["Personal"], "total": 1}
        self.assertEqual(await self.page(original_source), expected)
        self.assertEqual(await self.page(target_source), expected)
        self.assertEqual(response.json()["id"], target_id)
        self.assertEqual(response.json()["sighting_count"], 2)
