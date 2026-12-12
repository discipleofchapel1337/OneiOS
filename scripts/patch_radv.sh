#!/bin/bash
set -euo pipefail
python3 - <<'PY'
from pathlib import Path

def patch_file(p, old, new):
    txt = Path(p).read_text()
    assert old in txt, f"pattern not found in {p}"
    Path(p).write_text(txt.replace(old, new, 1))
    print(f"patched {p}")

patch_file(
    "out/radv-ios/mesa/src/amd/common/ac_gpu_info.c",
    "   info->has_userptr = !info->is_virtio;",
    "#ifdef HAVE_VDRM_DARWIN\n   info->has_userptr = true;\n#else\n   info->has_userptr = !info->is_virtio;\n#endif",
)

patch_file(
    "out/radv-ios/mesa/src/amd/common/ac_linux_drm.c",
    """#ifdef HAVE_AMDGPU_VIRTIO
   if (dev->is_virtio) {
      assert(false);
      return -1;
   }
#endif""",
    """#ifdef HAVE_AMDGPU_VIRTIO
#ifdef HAVE_VDRM_DARWIN
   int amdvgpu_create_bo_from_user_mem(amdvgpu_device_handle dev, void *cpu, uint64_t size, amdvgpu_bo_handle *bo);
   if (dev->is_virtio)
      return amdvgpu_create_bo_from_user_mem(dev->vdev, cpu, size, &bo->vbo);
#else
   if (dev->is_virtio) {
      assert(false);
      return -1;
   }
#endif
#endif""",
)

patch_file(
    "out/radv-ios/mesa/src/amd/common/virtio/amdgpu_virtio_bo.c",
    '#include "amdgpu_virtio_private.h"',
    '#include "amdgpu_virtio_private.h"\n#ifdef HAVE_VDRM_DARWIN\n#include "virtio/vdrm/vdrm_darwin.h"\n#endif',
)

h_bo = Path("out/radv-ios/mesa/src/amd/common/virtio/amdgpu_virtio.h")
h_txt = h_bo.read_text()
assert "#endif" in h_txt
idx = h_txt.rfind("#endif")
proto = "\n#ifdef HAVE_VDRM_DARWIN\nint amdvgpu_create_bo_from_user_mem(amdvgpu_device_handle dev, void *cpu, uint64_t size, amdvgpu_bo_handle *bo);\n#endif\n"
h_bo.write_text(h_txt[:idx] + proto + h_txt[idx:])
print("patched amdgpu_virtio.h")

append_bo = """
#ifdef HAVE_VDRM_DARWIN
int amdvgpu_create_bo_from_user_mem(amdvgpu_device_handle dev, void *cpu, uint64_t size, amdvgpu_bo_handle *bo)
{
   struct amdgpu_ccmd_gem_new_req req = {
      .hdr = AMDGPU_CCMD(GEM_NEW, sizeof(req)),
      .blob_id = p_atomic_inc_return(&dev->next_blob_id),
   };
   req.r.alloc_size = size;
   req.r.phys_alignment = 4096;
   req.r.preferred_heap = AMDGPU_GEM_DOMAIN_GTT;
   req.r.flags = AMDGPU_GEM_CREATE_CPU_ACCESS_REQUIRED;

   uint32_t kms_handle = vdrm_darwin_bo_create_user(dev->vdev, cpu, size, VIRTGPU_BLOB_FLAG_USE_MAPPABLE, req.blob_id, &req.hdr);
   if (kms_handle == 0) return -1;

   uint32_t res_id = vdrm_handle_to_res_id(dev->vdev, kms_handle);
   amdvgpu_bo_handle out = calloc(1, sizeof(struct amdvgpu_bo));
   if (!out) { vdrm_bo_close(dev->vdev, kms_handle); return -1; }
   out->dev = dev;
   out->size = size;
   out->host_blob = create_host_blob(kms_handle, res_id, size, &req);

   simple_mtx_lock(&dev->handle_to_vbo_mutex);
   _mesa_hash_table_u64_insert(dev->handle_to_vbo, out->host_blob->handle, out);
   simple_mtx_unlock(&dev->handle_to_vbo_mutex);

   p_atomic_set(&out->refcount, 1);
   *bo = out;
   return 0;
}
#endif
"""
p_bo = Path("out/radv-ios/mesa/src/amd/common/virtio/amdgpu_virtio_bo.c")
p_bo.write_text(p_bo.read_text() + append_bo)
print("patched amdgpu_virtio_bo.c")

patch_file(
    "out/radv-ios/mesa/src/amd/vulkan/winsys/amdgpu/radv_amdgpu_winsys.c",
    "   info->syncobj_sync_type = vk_drm_syncobj_get_type(fd);",
    "#ifdef HAVE_VDRM_DARWIN\n   info->syncobj_sync_type = vk_drm_syncobj_get_type_from_provider(ac_drm_device_get_sync_provider(dev));\n   info->base.has_timeline_syncobj = true;\n#else\n   info->syncobj_sync_type = vk_drm_syncobj_get_type(fd);\n#endif",
)

patch_file(
    "out/radv-ios/mesa/src/oneios/oneios_drm.c",
    """int
drmGetDevices2(uint32_t flags, drmDevicePtr devices[], int max_devices)
{
   (void)flags;
   (void)devices;
   (void)max_devices;
   return 0;   /* nothing to enumerate: a process asks oneios_drm_open() */
}""",
    """int
drmGetDevices2(uint32_t flags, drmDevicePtr devices[], int max_devices)
{
   (void)flags;
   if (!devices) return 1;
   if (max_devices <= 0) return 0;
   struct oneios_drm_device *d = calloc(1, sizeof(*d));
   if (!d) return -1;
   d->device.nodes = d->nodes;
   d->device.available_nodes = 1 << DRM_NODE_RENDER;
   d->device.bustype = DRM_BUS_PCI;
   d->device.businfo.pci = &d->bus;
   d->device.deviceinfo.pci = &d->info;
   d->info.vendor_id = 0x1002;
   d->info.device_id = 0x73a0;
   memcpy(d->render, "/dev/null", 10);
   d->nodes[DRM_NODE_RENDER] = d->render;
   devices[0] = &d->device;
   return 1;
}

int
drmDevicesEqual(drmDevicePtr a, drmDevicePtr b)
{
   if (a == b)
      return 1;
   if (!a || !b || a->bustype != b->bustype)
      return 0;
   if (a->bustype == DRM_BUS_PCI && a->deviceinfo.pci && b->deviceinfo.pci)
      return a->deviceinfo.pci->vendor_id == b->deviceinfo.pci->vendor_id &&
             a->deviceinfo.pci->device_id == b->deviceinfo.pci->device_id;
   return 1;
}""",
)


patch_file(
    "out/radv-ios/mesa/src/amd/vulkan/radv_physical_device.c",
    "      .timelineSemaphore = pdev->info.has_timeline_syncobj,",
    "      .timelineSemaphore = true,",
)

patch_file(
    "out/radv-ios/mesa/src/amd/vulkan/radv_physical_device.c",
    """   if (gtt_size > 0) {
      gart_index = pdev->memory_properties.memoryHeapCount++;
      pdev->heaps |= RADV_HEAP_GTT;
      pdev->memory_properties.memoryHeaps[gart_index] = (VkMemoryHeap){
         .size = gtt_size,
         .flags = 0,
      };
   }""",
    """   if (gtt_size > 0) {
      gart_index = pdev->memory_properties.memoryHeapCount++;
      pdev->heaps |= RADV_HEAP_GTT;
      pdev->memory_properties.memoryHeaps[gart_index] = (VkMemoryHeap){
         .size = gtt_size,
         .flags = VK_MEMORY_HEAP_DEVICE_LOCAL_BIT,
      };
   }""",
)

patch_file(
    "out/radv-ios/mesa/src/amd/vulkan/radv_physical_device.c",
    """   if (gart_index >= 0) {
      pdev->memory_domains[type_count] = RADEON_DOMAIN_GTT;
      pdev->memory_flags[type_count] = RADEON_FLAG_GTT_WC | RADEON_FLAG_CPU_ACCESS;
      pdev->memory_properties.memoryTypes[type_count++] = (VkMemoryType){
         .propertyFlags = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT,
         .heapIndex = gart_index,
      };
   }""",
    """   if (gart_index >= 0) {
      pdev->memory_domains[type_count] = RADEON_DOMAIN_GTT;
      pdev->memory_flags[type_count] = RADEON_FLAG_GTT_WC | RADEON_FLAG_CPU_ACCESS;
      pdev->memory_properties.memoryTypes[type_count++] = (VkMemoryType){
         .propertyFlags = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT | VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT,
         .heapIndex = gart_index,
      };
   }""",
)

patch_file(
    "out/radv-ios/mesa/src/amd/vulkan/radv_physical_device.c",
    """   if (gart_index >= 0) {
      pdev->memory_domains[type_count] = RADEON_DOMAIN_GTT;
      pdev->memory_flags[type_count] = RADEON_FLAG_CPU_ACCESS;
      pdev->memory_properties.memoryTypes[type_count++] = (VkMemoryType){
         .propertyFlags = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT |
                          VK_MEMORY_PROPERTY_HOST_CACHED_BIT,
         .heapIndex = gart_index,
      };""",
    """   if (gart_index >= 0) {
      pdev->memory_domains[type_count] = RADEON_DOMAIN_GTT;
      pdev->memory_flags[type_count] = RADEON_FLAG_CPU_ACCESS;
      pdev->memory_properties.memoryTypes[type_count++] = (VkMemoryType){
         .propertyFlags = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT | VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT |
                          VK_MEMORY_PROPERTY_HOST_CACHED_BIT,
         .heapIndex = gart_index,
      };""",
)


patch_file(
    "out/radv-ios/mesa/src/oneios/oneios_drm.c",
    """int
drmGetDeviceFromDevId(dev_t dev_id, uint32_t flags, drmDevicePtr *device)
{
   (void)dev_id;
   (void)flags;
   (void)device;
   return -ENODEV;
}""",
    """int
drmGetDeviceFromDevId(dev_t dev_id, uint32_t flags, drmDevicePtr *device)
{
   (void)flags;
   if (!device)
      return -EINVAL;
   struct stat st;
   if (stat("/dev/null", &st) != 0 || (dev_id != 0 && dev_id != st.st_rdev))
      return -ENODEV;
   struct oneios_drm_device *d = calloc(1, sizeof(*d));
   if (!d)
      return -ENOMEM;
   d->device.nodes = d->nodes;
   d->device.available_nodes = 1 << DRM_NODE_RENDER;
   d->device.bustype = DRM_BUS_PCI;
   d->device.businfo.pci = &d->bus;
   d->device.deviceinfo.pci = &d->info;
   d->info.vendor_id = 0x1002;
   d->info.device_id = 0x73a0;
   memcpy(d->render, "/dev/null", 10);
   d->nodes[DRM_NODE_RENDER] = d->render;
   *device = &d->device;
   return 0;
}""",
)

patch_file(
    "out/radv-ios/mesa/src/amd/vulkan/radv_device.c",
    "   radv_destroy_shader_arenas(device);",
    "   if (device->shader_arenas.next)\n      radv_destroy_shader_arenas(device);",
)

patch_file(
    "out/radv-ios/mesa/src/amd/vulkan/radv_device.c",
    """   /* VM_ALWAYS_VALID must be supported. */
   if (!pdev->info.has_vm_always_valid) {
      result = VK_ERROR_INITIALIZATION_FAILED;
      goto fail;
   }""",
    """   /* VM_ALWAYS_VALID must be supported (except virtio on older amdgpu kernels). */
   if (!pdev->info.has_vm_always_valid && !pdev->info.is_virtio) {
      result = VK_ERROR_INITIALIZATION_FAILED;
      goto fail;
   }""",
)


patch_file(
    "out/radv-ios/mesa/src/virtio/vdrm/vdrm_darwin.c",
    """      if (!ret && unfenced >= 0 && !for_submit)
         ret = -EINVAL;   /* as DRM: a syncobj with no fence, and the caller would not wait for one */""",
    """      if (!ret && unfenced >= 0 && !for_submit) {
         dw_say(true, "vdrm-darwin: sync_wait EINVAL (unfenced=%d, flags=0x%x)", unfenced, flags);
         ret = -EINVAL;
      }""",
)



patch_file(
    "out/radv-ios/mesa/src/amd/vulkan/radv_device.c",
    """VKAPI_ATTR VkResult VKAPI_CALL
radv_CreateDevice(""",
    """#ifdef __APPLE__
#include <os/log.h>
static PFN_vkQueueSubmit orig_QueueSubmit;
static PFN_vkQueueSubmit2 orig_QueueSubmit2;
static PFN_vkQueueWaitIdle orig_QueueWaitIdle;
static PFN_vkDeviceWaitIdle orig_DeviceWaitIdle;
static PFN_vkWaitForFences orig_WaitForFences;
static PFN_vkWaitSemaphores orig_WaitSemaphores;
static PFN_vkGetFenceStatus orig_GetFenceStatus;
static PFN_vkGetSemaphoreCounterValue orig_GetSemaphoreCounterValue;
static PFN_vkAllocateMemory orig_AllocateMemory;

static VkResult VKAPI_CALL dbg_QueueSubmit(VkQueue q, uint32_t c, const VkSubmitInfo *p, VkFence f) {
   VkResult r = orig_QueueSubmit(q, c, p, f);
   if (r < 0) os_log_error(OS_LOG_DEFAULT, "radv-dbg: QueueSubmit -> %d", r);
   return r;
}
static VkResult VKAPI_CALL dbg_QueueSubmit2(VkQueue q, uint32_t c, const VkSubmitInfo2 *p, VkFence f) {
   VkResult r = orig_QueueSubmit2(q, c, p, f);
   if (r < 0) os_log_error(OS_LOG_DEFAULT, "radv-dbg: QueueSubmit2 -> %d", r);
   return r;
}
static VkResult VKAPI_CALL dbg_QueueWaitIdle(VkQueue q) {
   VkResult r = orig_QueueWaitIdle(q);
   if (r < 0) os_log_error(OS_LOG_DEFAULT, "radv-dbg: QueueWaitIdle -> %d", r);
   return r;
}
static VkResult VKAPI_CALL dbg_DeviceWaitIdle(VkDevice d) {
   VkResult r = orig_DeviceWaitIdle(d);
   if (r < 0) os_log_error(OS_LOG_DEFAULT, "radv-dbg: DeviceWaitIdle -> %d", r);
   return r;
}
static VkResult VKAPI_CALL dbg_WaitForFences(VkDevice d, uint32_t c, const VkFence *f, VkBool32 all, uint64_t t) {
   VkResult r = orig_WaitForFences(d, c, f, all, t);
   if (r < 0) os_log_error(OS_LOG_DEFAULT, "radv-dbg: WaitForFences -> %d", r);
   return r;
}
static VkResult VKAPI_CALL dbg_WaitSemaphores(VkDevice d, const VkSemaphoreWaitInfo *p, uint64_t t) {
   VkResult r = orig_WaitSemaphores(d, p, t);
   if (r < 0) os_log_error(OS_LOG_DEFAULT, "radv-dbg: WaitSemaphores -> %d", r);
   return r;
}
static VkResult VKAPI_CALL dbg_GetFenceStatus(VkDevice d, VkFence f) {
   VkResult r = orig_GetFenceStatus(d, f);
   if (r < 0) os_log_error(OS_LOG_DEFAULT, "radv-dbg: GetFenceStatus -> %d", r);
   return r;
}
static VkResult VKAPI_CALL dbg_GetSemaphoreCounterValue(VkDevice d, VkSemaphore s, uint64_t *v) {
   VkResult r = orig_GetSemaphoreCounterValue(d, s, v);
   if (r < 0) os_log_error(OS_LOG_DEFAULT, "radv-dbg: GetSemaphoreCounterValue -> %d", r);
   return r;
}
static VkResult VKAPI_CALL dbg_AllocateMemory(VkDevice d, const VkMemoryAllocateInfo *p, const VkAllocationCallbacks *a, VkDeviceMemory *m) {
   VkResult r = orig_AllocateMemory(d, p, a, m);
   if (r < 0) os_log_error(OS_LOG_DEFAULT, "radv-dbg: AllocateMemory(size=%llu, type=%u) -> %d", (unsigned long long)p->allocationSize, p->memoryTypeIndex, r);
   return r;
}
#endif

VKAPI_ATTR VkResult VKAPI_CALL
radv_CreateDevice(""",
)

patch_file(
    "out/radv-ios/mesa/src/amd/vulkan/radv_device.c",
    "   init_dispatch_tables(device, pdev);",
    """   init_dispatch_tables(device, pdev);
#ifdef __APPLE__
   if (device->vk.dispatch_table.QueueSubmit && !orig_QueueSubmit) {
      orig_QueueSubmit = device->vk.dispatch_table.QueueSubmit;
      orig_QueueSubmit2 = device->vk.dispatch_table.QueueSubmit2;
      orig_QueueWaitIdle = device->vk.dispatch_table.QueueWaitIdle;
      orig_DeviceWaitIdle = device->vk.dispatch_table.DeviceWaitIdle;
      orig_WaitForFences = device->vk.dispatch_table.WaitForFences;
      orig_WaitSemaphores = device->vk.dispatch_table.WaitSemaphores;
      orig_GetFenceStatus = device->vk.dispatch_table.GetFenceStatus;
      orig_GetSemaphoreCounterValue = device->vk.dispatch_table.GetSemaphoreCounterValue;
      orig_AllocateMemory = device->vk.dispatch_table.AllocateMemory;
   }
   if (device->vk.dispatch_table.QueueSubmit) device->vk.dispatch_table.QueueSubmit = dbg_QueueSubmit;
   if (device->vk.dispatch_table.QueueSubmit2) device->vk.dispatch_table.QueueSubmit2 = dbg_QueueSubmit2;
   if (device->vk.dispatch_table.QueueWaitIdle) device->vk.dispatch_table.QueueWaitIdle = dbg_QueueWaitIdle;
   if (device->vk.dispatch_table.DeviceWaitIdle) device->vk.dispatch_table.DeviceWaitIdle = dbg_DeviceWaitIdle;
   if (device->vk.dispatch_table.WaitForFences) device->vk.dispatch_table.WaitForFences = dbg_WaitForFences;
   if (device->vk.dispatch_table.WaitSemaphores) device->vk.dispatch_table.WaitSemaphores = dbg_WaitSemaphores;
   if (device->vk.dispatch_table.GetFenceStatus) device->vk.dispatch_table.GetFenceStatus = dbg_GetFenceStatus;
   if (device->vk.dispatch_table.GetSemaphoreCounterValue) device->vk.dispatch_table.GetSemaphoreCounterValue = dbg_GetSemaphoreCounterValue;
   if (device->vk.dispatch_table.AllocateMemory) device->vk.dispatch_table.AllocateMemory = dbg_AllocateMemory;
#endif""",
)


patch_file(
    "out/radv-ios/mesa/src/virtio/vdrm/vdrm_darwin.c",
    """struct darwin_syncobj {
   uint32_t state;
   uint32_t ring;
   uint64_t fence;
};""",
    """struct darwin_tl_point {
   uint64_t point;
   uint32_t ring;
   uint64_t fence;
};

struct darwin_syncobj {
   uint32_t state;
   uint32_t ring;
   uint64_t fence;
   uint64_t tl_value;
   struct darwin_tl_point *tl_points;
   uint32_t tl_count;
   uint32_t tl_cap;
};""",
)

patch_file(
    "out/radv-ios/mesa/src/virtio/vdrm/vdrm_darwin.c",
    """static bool
dw_syncobj_signaled_locked(struct darwin_device *dw, const struct darwin_syncobj *s)
{
   return s->state == DARWIN_SYNC_SIGNALED ||
          (s->state == DARWIN_SYNC_FENCE && s->fence <= dw->done[s->ring]);
}""",
    """static bool
dw_syncobj_signaled_locked(struct darwin_device *dw, const struct darwin_syncobj *s)
{
   return s->state == DARWIN_SYNC_SIGNALED ||
          (s->state == DARWIN_SYNC_FENCE && s->fence <= dw->done[s->ring]);
}

static void
dw_syncobj_retire_locked(struct darwin_device *dw, struct darwin_syncobj *s)
{
   uint32_t keep = 0;
   for (uint32_t i = 0; i < s->tl_count; i++) {
      struct darwin_tl_point tp = s->tl_points[i];
      if (tp.fence <= dw->done[tp.ring]) {
         if (tp.point > s->tl_value)
            s->tl_value = tp.point;
      } else {
         s->tl_points[keep++] = tp;
      }
   }
   s->tl_count = keep;
}

static void
dw_syncobj_add_point_locked(struct darwin_syncobj *s, uint64_t point, uint32_t ring, uint64_t fence)
{
   if (point <= s->tl_value)
      return;
   if (s->tl_count == s->tl_cap) {
      uint32_t ncap = s->tl_cap ? s->tl_cap * 2 : 8;
      struct darwin_tl_point *np = realloc(s->tl_points, ncap * sizeof(*np));
      if (!np)
         return;
      s->tl_points = np;
      s->tl_cap = ncap;
   }
   s->tl_points[s->tl_count++] = (struct darwin_tl_point){
      .point = point,
      .ring = ring,
      .fence = fence,
   };
}""",
)

patch_file(
    "out/radv-ios/mesa/src/virtio/vdrm/vdrm_darwin.c",
    """   for (unsigned i = 0; i < p->num_in_syncobjs; i++) {
      struct darwin_syncobj *s = dw_syncobj(dw, p->in_syncobjs[i].handle);
      if (!s || s->state == DARWIN_SYNC_UNSIGNALED) {
         pthread_mutex_unlock(&dw->lock);
         return s ? -EINVAL : -ENOENT;
      }
      if (s->state != DARWIN_SYNC_FENCE || dw_syncobj_signaled_locked(dw, s) || (int)s->ring == p->ring_idx)
         continue;
      unsigned j = 0;
      while (j < num_waits && waits[j].ring != s->ring)
         j++;
      if (j == num_waits) {
         if (num_waits == ARRAY_SIZE(waits)) {
            pthread_mutex_unlock(&dw->lock);
            return -E2BIG;
         }
         waits[num_waits].ring = s->ring;
         waits[num_waits++].fence = s->fence;
      } else if (s->fence > waits[j].fence) {
         waits[j].fence = s->fence;
      }
   }""",
    """   for (unsigned i = 0; i < p->num_in_syncobjs; i++) {
      struct darwin_syncobj *s = dw_syncobj(dw, p->in_syncobjs[i].handle);
      if (!s) {
         pthread_mutex_unlock(&dw->lock);
         return -ENOENT;
      }
      uint64_t pt = p->in_syncobjs[i].point;
      uint32_t wait_ring = 0;
      uint64_t wait_fence = 0;
      bool need_wait = false;
      if (pt == 0) {
         if (s->state == DARWIN_SYNC_UNSIGNALED) {
            pthread_mutex_unlock(&dw->lock);
            return -EINVAL;
         }
         if (s->state == DARWIN_SYNC_FENCE && !dw_syncobj_signaled_locked(dw, s) && (int)s->ring != p->ring_idx) {
            wait_ring = s->ring;
            wait_fence = s->fence;
            need_wait = true;
         }
      } else {
         dw_syncobj_retire_locked(dw, s);
         if (s->tl_value < pt) {
            uint64_t best_pt = UINT64_MAX;
            for (uint32_t k = 0; k < s->tl_count; k++) {
               if (s->tl_points[k].point >= pt && s->tl_points[k].point < best_pt) {
                  best_pt = s->tl_points[k].point;
                  wait_ring = s->tl_points[k].ring;
                  wait_fence = s->tl_points[k].fence;
               }
            }
            if (best_pt != UINT64_MAX && (int)wait_ring != p->ring_idx)
               need_wait = true;
         }
      }
      if (!need_wait)
         continue;
      unsigned j = 0;
      while (j < num_waits && waits[j].ring != wait_ring)
         j++;
      if (j == num_waits) {
         if (num_waits == ARRAY_SIZE(waits)) {
            pthread_mutex_unlock(&dw->lock);
            return -E2BIG;
         }
         waits[num_waits].ring = wait_ring;
         waits[num_waits++].fence = wait_fence;
      } else if (wait_fence > waits[j].fence) {
         waits[j].fence = wait_fence;
      }
   }""",
)

patch_file(
    "out/radv-ios/mesa/src/virtio/vdrm/vdrm_darwin.c",
    """      for (unsigned i = 0; i < p->num_out_syncobjs; i++) {
         struct darwin_syncobj *s = dw_syncobj(dw, p->out_syncobjs[i].handle);
         if (s) {
            s->state = DARWIN_SYNC_FENCE;
            s->ring = p->ring_idx;
            s->fence = reply.fence;
         }
      }""",
    """      for (unsigned i = 0; i < p->num_out_syncobjs; i++) {
         struct darwin_syncobj *s = dw_syncobj(dw, p->out_syncobjs[i].handle);
         if (s) {
            uint64_t pt = p->out_syncobjs[i].point;
            if (pt == 0) {
               s->state = DARWIN_SYNC_FENCE;
               s->ring = p->ring_idx;
               s->fence = reply.fence;
            } else {
               dw_syncobj_add_point_locked(s, pt, p->ring_idx, reply.fence);
            }
         }
      }""",
)

patch_file(
    "out/radv-ios/mesa/src/virtio/vdrm/vdrm_darwin.c",
    """   if (s)
      s->state = DARWIN_SYNC_FREE;""",
    """   if (s) {
      free(s->tl_points);
      *s = (struct darwin_syncobj){0};
   }""",
)

patch_file(
    "out/radv-ios/mesa/src/virtio/vdrm/vdrm_darwin.c",
    """      *s = (struct darwin_syncobj){.state = state};""",
    """      free(s->tl_points);
      *s = (struct darwin_syncobj){.state = state};""",
)

patch_file(
    "out/radv-ios/mesa/src/virtio/vdrm/vdrm_darwin.c",
    """/* Binary syncobjs only: a point is 1 once signalled, else 0. */
static int
darwin_sync_query(struct util_sync_provider *p, uint32_t *handles, uint64_t *points, uint32_t count, uint32_t flags)
{
   struct darwin_device *dw = sync_dw(p);
   (void)flags;
   int ret = 0;
   pthread_mutex_lock(&dw->lock);
   for (uint32_t i = 0; i < count; i++) {
      struct darwin_syncobj *s = dw_syncobj(dw, handles[i]);
      if (!s)
         ret = -ENOENT;
      points[i] = s && dw_syncobj_signaled_locked(dw, s);
   }
   pthread_mutex_unlock(&dw->lock);
   return ret;
}

static int
darwin_sync_transfer(struct util_sync_provider *p, uint32_t dst_handle, uint64_t dst_point, uint32_t src_handle,
                     uint64_t src_point, uint32_t flags)
{
   struct darwin_device *dw = sync_dw(p);
   (void)flags;
   if (dst_point || src_point)
      return -ENOTSUP;   /* no timelines */
   pthread_mutex_lock(&dw->lock);
   struct darwin_syncobj *dst = dw_syncobj(dw, dst_handle), *src = dw_syncobj(dw, src_handle);
   if (dst && src) {
      *dst = *src;
      pthread_cond_broadcast(&dw->fenced);
   }
   pthread_mutex_unlock(&dw->lock);
   return dst && src ? 0 : -ENOENT;
}""",
    """static int
darwin_sync_timeline_signal(struct util_sync_provider *p, const uint32_t *handles, uint64_t *points, uint32_t count)
{
   struct darwin_device *dw = sync_dw(p);
   int ret = 0;
   pthread_mutex_lock(&dw->lock);
   for (uint32_t i = 0; i < count; i++) {
      struct darwin_syncobj *s = dw_syncobj(dw, handles[i]);
      if (!s) {
         ret = -ENOENT;
         continue;
      }
      if (points[i] > s->tl_value)
         s->tl_value = points[i];
   }
   pthread_cond_broadcast(&dw->fenced);
   pthread_mutex_unlock(&dw->lock);
   return ret;
}

static int
darwin_sync_timeline_wait(struct util_sync_provider *p, uint32_t *handles, uint64_t *points, unsigned num_handles,
                          int64_t timeout_nsec, unsigned flags, uint32_t *first_signaled)
{
   if (num_handles == 0)
      return 0;
   struct darwin_device *dw = sync_dw(p);
   const bool all = flags & DRM_SYNCOBJ_WAIT_FLAGS_WAIT_ALL;

   for (;;) {
      int ret = 0, signaled = -1, pending = -1, unfenced = -1;
      uint32_t ring = 0;
      uint64_t fence = 0;
      pthread_mutex_lock(&dw->lock);
      for (unsigned i = 0; i < num_handles; i++) {
         struct darwin_syncobj *s = dw_syncobj(dw, handles[i]);
         if (!s) {
            ret = -ENOENT;
            break;
         }
         dw_syncobj_retire_locked(dw, s);
         if (s->tl_value >= points[i]) {
            if (signaled < 0)
               signaled = i;
            continue;
         }
         uint64_t best_pt = UINT64_MAX;
         uint32_t best_ring = 0;
         uint64_t best_fence = 0;
         for (uint32_t k = 0; k < s->tl_count; k++) {
            if (s->tl_points[k].point >= points[i] && s->tl_points[k].point < best_pt) {
               best_pt = s->tl_points[k].point;
               best_ring = s->tl_points[k].ring;
               best_fence = s->tl_points[k].fence;
            }
         }
         if (best_pt != UINT64_MAX) {
            if (pending < 0) {
               pending = i;
               ring = best_ring;
               fence = best_fence;
            }
         } else {
            if (unfenced < 0)
               unfenced = i;
         }
      }
      if (!ret && unfenced >= 0 && (all || (signaled < 0 && pending < 0))) {
         const int64_t now = os_time_get_nano();
         if (timeout_nsec <= now) {
            ret = -ETIME;
         } else if (timeout_nsec == INT64_MAX) {
            pthread_cond_wait(&dw->fenced, &dw->lock);
            pthread_mutex_unlock(&dw->lock);
            continue;
         } else {
            struct timespec until;
            clock_gettime(CLOCK_REALTIME, &until);
            const int64_t rel = timeout_nsec - now;
            until.tv_sec += rel / 1000000000;
            until.tv_nsec += rel % 1000000000;
            if (until.tv_nsec >= 1000000000) {
               until.tv_sec++;
               until.tv_nsec -= 1000000000;
            }
            pthread_cond_timedwait(&dw->fenced, &dw->lock, &until);
            pthread_mutex_unlock(&dw->lock);
            continue;
         }
      }
      pthread_mutex_unlock(&dw->lock);
      if (ret) {
         errno = -ret;
         return ret;
      }
      if (pending < 0 || (!all && signaled >= 0)) {
         if (first_signaled)
            *first_signaled = signaled >= 0 ? (uint32_t)signaled : 0;
         return 0;
      }
      const int64_t now = os_time_get_nano();
      uint64_t rel;
      if (timeout_nsec == INT64_MAX)
         rel = DARWIN_FOREVER_NS;
      else
         rel = timeout_nsec > now ? (uint64_t)(timeout_nsec - now) : 0;
      ret = dw_wait(dw, ring, fence, rel);
      if (ret) {
         errno = -ret;
         return ret;
      }
      if (!all) {
         if (first_signaled)
            *first_signaled = pending;
         return 0;
      }
   }
}

static int
darwin_sync_query(struct util_sync_provider *p, uint32_t *handles, uint64_t *points, uint32_t count, uint32_t flags)
{
   struct darwin_device *dw = sync_dw(p);
   (void)flags;
   int ret = 0;
   pthread_mutex_lock(&dw->lock);
   for (uint32_t i = 0; i < count; i++) {
      struct darwin_syncobj *s = dw_syncobj(dw, handles[i]);
      if (!s) {
         ret = -ENOENT;
         points[i] = 0;
         continue;
      }
      dw_syncobj_retire_locked(dw, s);
      if (s->tl_value > 0 || s->tl_count > 0)
         points[i] = s->tl_value;
      else
         points[i] = dw_syncobj_signaled_locked(dw, s);
   }
   pthread_mutex_unlock(&dw->lock);
   return ret;
}

static int
darwin_sync_transfer(struct util_sync_provider *p, uint32_t dst_handle, uint64_t dst_point, uint32_t src_handle,
                     uint64_t src_point, uint32_t flags)
{
   struct darwin_device *dw = sync_dw(p);
   (void)flags;
   pthread_mutex_lock(&dw->lock);
   struct darwin_syncobj *dst = dw_syncobj(dw, dst_handle), *src = dw_syncobj(dw, src_handle);
   if (dst && src) {
      dw_syncobj_retire_locked(dw, src);
      if (src_point == 0 && dst_point == 0) {
         free(dst->tl_points);
         dst->state = src->state;
         dst->ring = src->ring;
         dst->fence = src->fence;
         dst->tl_value = 0;
         dst->tl_points = NULL;
         dst->tl_count = 0;
         dst->tl_cap = 0;
      } else if (src_point > 0 && dst_point == 0) {
         free(dst->tl_points);
         dst->tl_points = NULL;
         dst->tl_count = 0;
         dst->tl_cap = 0;
         dst->tl_value = 0;
         if (src->tl_value >= src_point) {
            dst->state = DARWIN_SYNC_SIGNALED;
         } else {
            uint64_t best_pt = UINT64_MAX;
            uint32_t best_ring = 0;
            uint64_t best_fence = 0;
            for (uint32_t k = 0; k < src->tl_count; k++) {
               if (src->tl_points[k].point >= src_point && src->tl_points[k].point < best_pt) {
                  best_pt = src->tl_points[k].point;
                  best_ring = src->tl_points[k].ring;
                  best_fence = src->tl_points[k].fence;
               }
            }
            if (best_pt != UINT64_MAX) {
               dst->state = DARWIN_SYNC_FENCE;
               dst->ring = best_ring;
               dst->fence = best_fence;
            } else {
               dst->state = DARWIN_SYNC_UNSIGNALED;
            }
         }
      } else if (dst_point > 0) {
         if (src_point == 0) {
            if (dw_syncobj_signaled_locked(dw, src)) {
               if (dst_point > dst->tl_value)
                  dst->tl_value = dst_point;
            } else if (src->state == DARWIN_SYNC_FENCE) {
               dw_syncobj_add_point_locked(dst, dst_point, src->ring, src->fence);
            }
         } else {
            if (src->tl_value >= src_point) {
               if (dst_point > dst->tl_value)
                  dst->tl_value = dst_point;
            } else {
               for (uint32_t k = 0; k < src->tl_count; k++) {
                  if (src->tl_points[k].point >= src_point) {
                     dw_syncobj_add_point_locked(dst, dst_point, src->tl_points[k].ring, src->tl_points[k].fence);
                     break;
                  }
               }
            }
         }
      }
      pthread_cond_broadcast(&dw->fenced);
   }
   pthread_mutex_unlock(&dw->lock);
   return dst && src ? 0 : -ENOENT;
}""",
)

patch_file(
    "out/radv-ios/mesa/src/virtio/vdrm/vdrm_darwin.c",
    """      .timeline_signal = NULL,   /* no timelines: has_timeline_syncobj stays false */
      .timeline_wait = NULL,""",
    """      .timeline_signal = darwin_sync_timeline_signal,
      .timeline_wait = darwin_sync_timeline_wait,""",
)


patch_file(
    "out/radv-ios/mesa/src/virtio/vdrm/vdrm_darwin.c",
    """      pthread_mutex_unlock(&dw->lock);
      if (ret)
         return ret;""",
    """      pthread_mutex_unlock(&dw->lock);
      if (ret) {
         errno = -ret;
         return ret;
      }""",
)

patch_file(
    "out/radv-ios/mesa/src/virtio/vdrm/vdrm_darwin.c",
    """      ret = dw_wait(dw, ring, fence, rel);
      if (ret)
         return ret;""",
    """      ret = dw_wait(dw, ring, fence, rel);
      if (ret) {
         errno = -ret;
         return ret;
      }""",
)


patch_file(
    "out/radv-ios/mesa/src/virtio/vdrm/vdrm_darwin.c",
    """   int ret = darwin_execbuf_locked(vdev, &p, vdev->reqbuf, vdev->reqbuf_len);
   if (ret)
      return ret;

   vdev->reqbuf_len = 0;
   vdev->reqbuf_cnt = 0;""",
    """   int ret = darwin_execbuf_locked(vdev, &p, vdev->reqbuf, vdev->reqbuf_len);
   vdev->reqbuf_len = 0;
   vdev->reqbuf_cnt = 0;
   if (ret)
      return ret;""",
)

patch_file(
    "out/radv-ios/mesa/src/virtio/vdrm/vdrm_darwin.c",
    """   const struct droidvm_virtgpu_wait_fence wait = {ring, 0, fence, timeout_ns};
   kern_return_t kr = dw_call(dw, DROIDVM_VIRTGPU_WAIT_FENCE, &wait, sizeof(wait), NULL, 0);
   if (kr != KERN_SUCCESS)
      return kr_to_errno(kr);
   pthread_mutex_lock(&dw->lock);
   if (fence > dw->done[ring])
      dw->done[ring] = fence;
   pthread_mutex_unlock(&dw->lock);""",
    """   const struct droidvm_virtgpu_wait_fence wait = {ring, 0, fence, timeout_ns};
   const int64_t t0 = os_time_get_nano();
   kern_return_t kr = dw_call(dw, DROIDVM_VIRTGPU_WAIT_FENCE, &wait, sizeof(wait), NULL, 0);
   const int64_t dt_ms = (os_time_get_nano() - t0) / 1000000ll;
   if (kr != KERN_SUCCESS || dt_ms >= 100)
      dw_say(kr != KERN_SUCCESS, "vdrm-darwin: WAIT_FENCE ring %u fence %llu kr=0x%x took=%lldms",
             ring, (unsigned long long)fence, kr, (long long)dt_ms);
   if (kr != KERN_SUCCESS)
      return kr_to_errno(kr);
   pthread_mutex_lock(&dw->lock);
   if (fence > dw->done[ring]) {
      dw->done[ring] = fence;
      pthread_cond_broadcast(&dw->fenced);
   }
   pthread_mutex_unlock(&dw->lock);""",
)

# VK_ENTRY_WEAK kept as standard weak definition
PY
