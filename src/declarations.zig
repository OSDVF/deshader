// Copyright (C) 2025  Ondřej Sabela
//
// SPDX-License-Identifier: LicenseRef-MITNC-1.1
// Rights-Reserved: TDM reserved under EU 2019/790 Art. 4(3), subject to LICENSE
//
// This file is part of Deshader and is licensed under the
// MIT + No Capture License (MITNC-1.1). See LICENSE.md for details.

//! Container module for importing various declaration modules

pub const instrumentation = @import("declarations/instrumentation.zig");
pub const types = @import("declarations/types.zig");
pub const shaders = @import("declarations/shaders.zig");
