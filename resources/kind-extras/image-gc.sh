# Image garbage collection on the kind nodes, sourced by kind-cluster.sh
#   KIND_IMAGE_GC_MAX_AGE how long an image can go unused before kubelet removes it, default 72h, 0s turns it off

export KIND_IMAGE_GC_MAX_AGE="${KIND_IMAGE_GC_MAX_AGE:-72h}"
