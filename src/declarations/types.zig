// Copyright (C) 2025  Ondřej Sabela
//
// SPDX-License-Identifier: LicenseRef-MITNC-1.1
// Rights-Reserved: TDM reserved under EU 2019/790 Art. 4(3), subject to LICENSE
//
// This file is part of Deshader and is licensed under the
// MIT + No Capture License (MITNC-1.1). See LICENSE.md for details.

// #STUBS START HERE

/// Handle to an object created in the backend API.
/// For example: GL_BUFFER or GL_TEXTURE
pub const PlatformRef = u64; // 64bit because Vulkan always uses 64bit handles
pub const Stage = opaque {};
pub const Service = opaque {};
