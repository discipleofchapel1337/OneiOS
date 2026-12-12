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
    "#ifdef HAVE_VDRM_DARWIN\n   info->syncobj_sync_type = vk_drm_syncobj_get_type_from_provider(ac_drm_device_get_sync_provider(dev));\n#else\n   info->syncobj_sync_type = vk_drm_syncobj_get_type(fd);\n#endif",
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
    "out/radv-ios/mesa/src/virtio/vdrm/vdrm_darwin.c",
    """   if (dst_point || src_point)
      return -ENOTSUP;   /* no timelines */""",
    """   if (dst_point || src_point) {
      dw_say(true, "vdrm-darwin: sync_transfer ENOTSUP (dst_pt=%llu src_pt=%llu)", (unsigned long long)dst_point, (unsigned long long)src_point);
      return -ENOTSUP;   /* no timelines */
   }""",
)

patch_file(
    "out/radv-ios/mesa/src/virtio/vdrm/vdrm_darwin.c",
    """      if (!s || s->state == DARWIN_SYNC_UNSIGNALED) {
         pthread_mutex_unlock(&dw->lock);
         return s ? -EINVAL : -ENOENT;
      }""",
    """      if (!s || s->state == DARWIN_SYNC_UNSIGNALED) {
         dw_say(true, "vdrm-darwin: execbuf in_syncobj[%u] handle=%u %s", i, p->in_syncobjs[i].handle, s ? "UNSIGNALED" : "ENOENT");
         pthread_mutex_unlock(&dw->lock);
         return s ? -EINVAL : -ENOENT;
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

# VK_ENTRY_WEAK kept as standard weak definition
PY
