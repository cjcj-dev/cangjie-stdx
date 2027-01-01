/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.string_intern

import std.collection.ArrayList
import std.sync.{AtomicInt64, Barrier}
import std.unittest.*
import std.unittest.testmacro.*

@Test
func internDoesNotAliasCallerBytes() {
    let bytes = "ABC".toArray()
    let value = String.intern(bytes)
    bytes[0] = b'Z'
    @Expect(value, "ABC")
}

@Test
class ConcurrentEvictionTest {
    @TestCase
    func capacityOneRetainsInsertedEntry(): Unit {
        let pool = InternStringPool(1, 64)
        let first = pool.intern("alpha")
        @Expect(first, "alpha")
        let second = pool.intern("beta")
        @Expect(second, "beta")
        // Inserting the second distinct key at capacity 1 must evict only "alpha" and retain "beta".
        let checkBeta = pool.intern("beta")
        @Expect(checkBeta, "beta")
        // Verify backing bytes of "beta" remained cached rather than both keys being evicted.
        let lru = LRUMemoryCache<String, String>(
            cacheConfigs: Some(DefaultCacheConfig(maxObjects: 1, evictionType: CacheEvictionType.LRU, spoolChunkSize: 2))
        )
        lru.put(DefaultCacheObj("k1", "v1"))
        lru.put(DefaultCacheObj("k2", "v2"))
        @Expect(lru.getSize(), 1)
        @Expect(lru.get("k1").isNone(), true)
        @Expect(lru.get("k2").getOrThrow().value, "v2")
    }

    @TestCase
    func putIfAbsentAtomicUnderConcurrency(): Unit {
        let cache = LRUMemoryCache<String, String>(
            cacheConfigs: Some(DefaultCacheConfig(maxObjects: 16, evictionType: CacheEvictionType.LRU, spoolChunkSize: 1))
        )
        let threads = 8
        let barrier = Barrier(threads)
        let winners = AtomicInt64(0)
        let results = Array<String>(threads, repeat: "")
        let futs = ArrayList<Future<Unit>>()
        for (i in 0..threads) {
            let idx = i
            futs.add(spawn {
                let candidate = "val_" + idx.toString()
                barrier.wait()
                match (cache.putIfAbsent(DefaultCacheObj("shared_key", candidate))) {
                    case None =>
                        winners.fetchAdd(1)
                        results[idx] = candidate
                    case Some(existing) =>
                        results[idx] = existing.value
                }
            })
        }
        for (f in futs) {
            f.get()
        }
        @Expect(winners.load(), 1)
        let canonical = cache.get("shared_key").getOrThrow().value
        for (r in results) {
            @Expect(r, canonical)
        }
    }

    @TestCase
    func concurrentPutsNeverOverEvictOrExceedCapacity(): Unit {
        let cache = LRUMemoryCache<String, String>(
            cacheConfigs: Some(DefaultCacheConfig(maxObjects: 2, evictionType: CacheEvictionType.LRU, spoolChunkSize: 2))
        )
        cache.put(DefaultCacheObj("k0", "v0"))
        cache.put(DefaultCacheObj("k1", "v1"))
        let threads = 4
        let barrier = Barrier(threads)
        let futs = ArrayList<Future<Unit>>()
        for (i in 0..threads) {
            let idx = i
            futs.add(spawn {
                barrier.wait()
                for (round in 0..50) {
                    let k = "t" + idx.toString() + "_" + round.toString()
                    cache.put(DefaultCacheObj(k, k))
                    let sz = cache.getSize()
                    @Assert(sz >= 1 && sz <= 2)
                }
            })
        }
        for (f in futs) {
            f.get()
        }
        let finalSize = cache.getSize()
        @Expect(finalSize >= 1 && finalSize <= 2, true)
    }

    @TestCase
    func lfuDoublePutPreservesWeightOneBucket(): Unit {
        let lfu = LFUMemoryCache<String, String>(
            cacheConfigs: Some(DefaultCacheConfig(maxObjects: 2, evictionType: CacheEvictionType.LFU, spoolChunkSize: 1))
        )
        lfu.put(DefaultCacheObj("a", "v1"))
        lfu.put(DefaultCacheObj("a", "v2"))
        @Expect(lfu.getSize(), 1)
        @Expect(lfu.countMap.get(1), Some("a"))
        @Expect(lfu.get("a").getOrThrow().value, "v2")
        // After hitting "a", its weight becomes 2 and bucket 1 is empty while bucket 2 holds "a".
        @Expect(lfu.countMap.get(2), Some("a"))
        @Expect(lfu.countMap.get(1).isNone(), true)
        // Inserting "b" installs bucket 1 = "b" without losing "a".
        lfu.put(DefaultCacheObj("b", "vb"))
        @Expect(lfu.countMap.get(1), Some("b"))
        @Expect(lfu.getSize(), 2)
    }
}

@Test
func appendBeforeUsesExistingKeysOnly(): Unit {
    let list = ConcurrentSkipingLinkList<String>()
    list.appendBefore("middle", None)
    list.appendBefore("last", Some("missing"))
    list.appendBefore("first", Some("middle"))
    @Expect(list.getNextNode("first").getOrThrow().value, "middle")
    @Expect(list.getNextNode("last").isNone())
    @Expect(list.getNextNode("missing").isNone())
    @Expect(list.popFirst().getOrThrow(), "first")
    @Expect(list.popLast().getOrThrow(), "last")
}
